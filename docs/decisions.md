# Design decisions

Short records of the choices that shape this project: what was decided, why, and what was given up.

## 1. Azure Functions runs the watcher; GitHub only builds and deploys it

**Decision.** A timer-triggered function on the Flex Consumption plan does the daily check. GitHub Actions runs the tests and deploys.

**Why.** A scheduled GitHub workflow was the first idea, but GitHub disables scheduled workflows in a public repository after 60 days without activity, the schedule is best effort, and its logs would be public. An Azure timer has none of those problems, its logs stay private, and the function can use a managed identity instead of a federated app registration.

**Given up.** It needs an Azure subscription. The cost is about $0–1 a month.

**Flex rather than the older Consumption plan.** Linux Consumption is being retired and stops at PowerShell 7.4, whose support has ended. Windows Consumption still needs a storage account key for its file share; Flex can reach its storage with the managed identity alone.

## 2. A user-assigned identity, not a system-assigned one

**Why.** The Graph permission is a tenant-wide admin consent. On a user-assigned identity it is granted once and survives the function app being deleted and re-created. Terraform can also grant every role before the app exists, so the app's first start already has access to its storage.

## 3. Read-only Graph access

`Application.Read.All` is the smallest permission that can see credential metadata. Graph never returns secret values through it, only key IDs, names and dates. The watcher can't change or rotate anything. Apple token checks are optional because they need an Intune read permission that Microsoft rates as high privilege.

**Not done: automatic rotation.** Rotating someone else's credential is only half the job (the app has to be updated too), and it would need write access to every app in the tenant. The watcher tells the owner what to do instead.

## 4. No keys anywhere

- Storage: shared keys off; the function uses its identity for host storage, the deployment package and the state table.
- Application Insights and Log Analytics: local authentication off; telemetry is sent with the identity.
- Publishing: FTP and basic-auth deployment off; GitHub deploys through OIDC with a role scoped to this one app.
- The two remaining sensitive values (Teams webhook URL, heartbeat URL) are capability URLs. They live in Key Vault, are set by hand after deployment (so they never touch Terraform state) and are read by the function at run time, so a new value works on the next run without a restart.

## 5. Table Storage for state, and alerts only on a tier change

**Why.** Without state, a daily check either alerts every day (people stop reading) or never repeats (one missed message and the warning is gone). The table remembers the last tier each credential alerted on; a credential alerts again only when it moves into a more urgent tier. Tiers only get worse with time, so each credential produces at most five alerts in its life.

**Baseline.** The first run records everything and sends one summary card instead of one alert per old secret.

**Digest.** Every Monday a digest lists everything that needs attention. It goes out even when nothing is due, so a silent channel never has to be interpreted.

**Alternative considered.** GitHub Issues as the state store gives an audit trail for free, but writing issues from Azure would need a GitHub App private key stored in Azure: a long-lived secret again.

## 6. Fail closed, and never lose an alert

The run reads the whole tenant before it writes anything. If any Graph page fails (after retries for throttling and server errors), the run stops and changes nothing: a credential that was simply not read must never look deleted.

The Teams card is posted **before** state is saved. If Teams rejects it, the run fails and the same alerts go out next time. If Teams has no URL yet, alerts are held rather than marked as sent. The cost is that a crash between posting and saving can send an alert twice; a duplicate is better than a missed expiry.

## 7. The heartbeat lives outside Azure

Alerts inside Azure only fire when something runs and reports a failure. The worst failure is the watcher not running at all, and an alert rule in the same subscription goes quiet with it (subscription disabled, resource group deleted, rule removed). Healthchecks.io expects a ping after every complete run and alerts after 26 hours of silence. A missed alert would need Azure and Healthchecks.io to fail at the same time. It's open source, so it can be self-hosted, just not in the same subscription.

## 8. Plain REST, no SDKs

The function calls Graph, Key Vault and Table Storage with `Invoke-RestMethod`. There are no modules to download (Flex Consumption has no managed dependencies), cold starts stay short, and every request goes through one small, tested wrapper that handles retries, `Retry-After` and error messages that never contain URLs.

## 9. The function app is written with `azapi`

`azurerm_function_app_flex_consumption` always writes an `AzureWebJobsStorage` connection string, with an empty account key when the app uses an identity (see `ExpandSiteConfigFunctionFlexConsumptionApp` in the provider's source). The Functions host reads that string before the identity-based settings, and the storage account rejects keys anyway. Writing the site with `azapi_resource` sets exactly the identity-based settings and nothing else. Everything else stays on `azurerm`.

## 10. App names are untrusted input

Anyone allowed to register apps (by default, every user) chooses the names that end up in your alerts channel. Card text is stripped of control and invisible characters, Markdown is escaped, and `scheme://` is broken, so a name can't render as a link or hide text.

## 11. A person runs Terraform, not CI

Creating role assignments and granting a Graph app role need Owner and Privileged Role Administrator rights. Giving those to a pipeline identity would make the pipeline the most powerful identity in the tenant. Infrastructure changes are rare, so they're applied by an admin from Cloud Shell; CI checks formatting and validity on every pull request.
