# Design decisions

Short records of the choices that shape this project: what was decided, why, and what was given up.

## 1. Azure Functions runs the watcher; GitHub only tests and deploys it

**Decision.** A timer-triggered function on the Flex Consumption plan does the daily check. GitHub Actions runs the tests and can deploy (see decision 12).

**Why.** A scheduled GitHub workflow was the first idea, but GitHub disables scheduled workflows in a public repository after 60 days without activity, the schedule is best effort, and its logs would be public. An Azure timer has none of those problems, its logs stay private, and the function can use a managed identity instead of a federated app registration.

**Given up.** It needs an Azure subscription. The cost is about $0–1 a month.

**Flex rather than the older Consumption plan.** Linux Consumption is being retired and stops at PowerShell 7.4, whose support has ended. Windows Consumption still needs a storage account key for its file share; Flex can reach its storage with the managed identity alone.

## 2. A user-assigned identity, not a system-assigned one

**Why.** The Graph permission is a tenant-wide admin consent. On a user-assigned identity it is granted once and survives the function app being deleted and re-created. Terraform can also grant every role before the app exists, so the app's first start already has access to its storage.

## 3. Read-only Graph access

`Application.Read.All` is the smallest permission that can see credential metadata. Graph never returns secret values through it, only key IDs, names and dates. The watcher can't change or rotate anything. Apple token checks are optional because they need an Intune read permission that Microsoft rates as high privilege. According to Graph's documentation, the answer for VPP tokens includes the token itself. The watcher uses only its name, Apple ID and date, and never stores or logs the rest.

**Not done: automatic rotation.** Rotating someone else's credential is only half the job (the app has to be updated too), and it would need write access to every app in the tenant. The watcher tells the owner what to do instead.

## 4. No keys anywhere

- Storage: shared keys off; the function uses its identity for host storage, the deployment package and the state table.
- Application Insights and Log Analytics: local authentication off; telemetry is sent with the identity.
- Publishing: FTP and basic-auth deployment off; GitHub deploys through OIDC with a role scoped to this one app.
- The remaining sensitive values (the Teams webhook URL and two ping URLs) are capability URLs. They live in Key Vault, are set by hand after deployment (so they never touch Terraform state) and are read by the function at run time, so a new value works on the next run without a restart.

## 5. Table Storage for state, and alerts only on a tier change

**Why.** Without state, a daily check either alerts every day (people stop reading) or never repeats (one missed message and the warning is gone). The table remembers the last tier each credential alerted on; a credential alerts again only when it moves into a more urgent tier.

**Renewals.** A renewed app secret or SAML certificate is a new credential with a new ID. An Apple token isn't: it keeps its ID and only its date moves. So when a date moves later, that credential's warnings start over. The first version missed this, and a token renewed at the last minute would have stayed silent the next year.

**First run.** It records everything and sends one summary instead of one alert per old secret. Nothing is recorded until that summary has gone out and the whole tenant was read, because every later alert is measured against it.

**Digest.** Every week a digest names everything that needs attention. It goes out even when nothing is due, so a silent channel never has to be interpreted. If the digest day's run fails, the digest goes out on the next good one.

**Nothing is hidden.** When there's more than fits on one card, there are more cards. Credentials that expired over 30 days ago are only counted: a tenant can have hundreds, and they used to push the urgent ones off the card.

**Alternative considered.** GitHub Issues as the state store gives an audit trail for free, but writing issues from Azure would need a GitHub App private key stored in Azure: a long-lived secret again.

## 6. When something fails, lose as little as possible

**Each source stands alone.** App registrations, enterprise apps and the three Apple endpoints are read separately. A list that can't be read to the end adds nothing, and what was known about it stays in the table: a credential that wasn't read must never look deleted. The other sources carry on. One of the Apple endpoints only exists in Graph's beta, and its failure shouldn't silence a warning about a payment app.

**The run still counts as failed**, so somebody hears about the gap. The digest names what's missing.

**Teams first, then the table.** A card is posted before its alerts are marked as sent, and only what Teams accepted is marked. If Teams rejects a card, or has no URL yet, those alerts go out next time. A crash between posting and saving can send an alert twice; a duplicate is better than a missed expiry.

**Three attempts, five minutes apart, inside one run.** The Functions host has its own retry policy, but for a timer it is lost when the instance is recycled between attempts, and here it scales to zero. The heartbeat hears about a failure only after the last attempt.

## 7. Two signals that don't depend on Azure or Teams

**The heartbeat** covers the watcher not running at all. Alerts inside Azure only fire when something runs and reports a failure, and a rule in the same subscription goes quiet with it (subscription disabled, resource group deleted, rule removed). Healthchecks.io expects a ping after every complete run and alerts after 26 hours of silence.

**The urgent check** covers Teams. A Teams webhook answers "accepted" before the workflow has posted anything, so a workflow that broke later looks like success to the watcher. While anything has seven days or less to go, a second check is red and sends an email. It turns green a week after the expiry, so an abandoned secret can't keep it red.

**What's left.** If Teams breaks silently, warnings earlier than seven days are missed until someone notices that the weekly digest didn't come. Both checks receive counts only, never names. Healthchecks.io is open source, so it can be self-hosted, just not in the same subscription.

## 8. Plain REST, no SDKs

The function calls Graph, Key Vault and Table Storage with `Invoke-RestMethod`. There are no modules to download (Flex Consumption has no managed dependencies), cold starts stay short, and every request goes through one small, tested wrapper that handles retries, `Retry-After` and error messages that never contain URLs.

## 9. The function app and the state table are written with `azapi`

`azurerm_function_app_flex_consumption` always writes an `AzureWebJobsStorage` connection string, with an empty account key when the app uses an identity (see `ExpandSiteConfigFunctionFlexConsumptionApp` in the provider's source). The Functions host reads that string before the identity-based settings, and the storage account rejects keys anyway. Writing the site with `azapi_resource` sets exactly the identity-based settings and nothing else.

`azurerm_storage_table` creates the table through the table service. With shared keys off, that needs a data role, and an Owner doesn't have one on an account that was made a minute ago, so the first `terraform apply` would stop with a 403. Through Resource Manager the Owner role is enough.

Everything else stays on `azurerm`.

## 10. App names are untrusted input

Anyone allowed to register apps (by default, every user) chooses the names that end up in your alerts channel. Card text is stripped of control and invisible characters, Markdown is escaped, and `scheme://` is broken, so a name can't render as a link or hide text.

## 11. A person runs Terraform, not CI

Creating role assignments and granting a Graph app role need Owner and Privileged Role Administrator rights. Giving those to a pipeline identity would make the pipeline the most powerful identity in the tenant. Infrastructure changes are rare, so they're applied by an admin from Cloud Shell; CI checks formatting and validity on every push, and plans the configuration with fake providers.

## 12. GitHub is optional

**Why.** Connecting a repository means trusting everyone who can push to it with code that runs in the tenant. That's fine for your own tenant. In a client's tenant it's a supplier risk, and a public repository's workflow logs would show the client's tenant and subscription IDs. So the deploy identity only exists when `github_repository` is set, and the same code can be deployed from Cloud Shell with two commands.

**The subject includes GitHub's numeric IDs.** Since 15 July 2026 GitHub signs new and renamed repositories in as `owner@id/name@id`. That's safer, because nobody can take over a deleted name, but a name-only rule in Azure no longer matches. Terraform warns when the IDs are missing.

## 13. P2P Server is skipped

Entra creates this app in tenants with Entra-joined devices, renews its certificates itself and leaves the old ones behind. Without an exception it would raise a false alarm every year. It is recognised by the name `urn:p2p_cert`, which is how Microsoft tells admins to identify it, and not by its display name, which anyone can copy.
