# Setting it up

About 45 minutes, all in a browser. Nothing is installed on your computer.

Setting this up for a client? Read [For a client's tenant](#for-a-clients-tenant) first.

## What you need

- An **Azure subscription** in the tenant you want to watch, where you're an **Owner** (Terraform creates role assignments and registers resource providers).
- The Entra role **Privileged Role Administrator** or **Global Administrator** in that tenant, to grant the watcher read access to Microsoft Graph. This is a tenant-wide permission, so get it approved first if the tenant isn't yours.
- Both on the same account, and the account has to exist in that tenant.
- A **Teams** channel for alerts and a free **[Healthchecks.io](https://healthchecks.io)** account.
- A **GitHub** account, only if GitHub should deploy the code.

## 1. Choose how the code reaches Azure

| | From Cloud Shell | From GitHub Actions |
|---|---|---|
| Good for | A client's tenant, or code you rarely change | Your own tenant, while you work on the code |
| Who can change what runs | Someone with rights on the app in Azure | Anyone who can push to `main` |
| New versions | You run two commands | Deployed when the tests pass |

**From Cloud Shell:** nothing to prepare. Go to step 2.

**From GitHub Actions:**

1. Fork or copy this repository. Want another name? Rename it now: the name is part of how GitHub signs in to Azure.
2. In **Settings › Environments**, create an environment named `production`. Under **Deployment branches and tags**, pick **Selected branches and tags** and add `main`. Only jobs in this environment can sign in to Azure, and only from `main`.
3. Print the repository's identity and keep it for step 2:

   ```bash
   curl -s https://api.github.com/repos/<owner>/<repository> | jq -r '"\(.owner.login)@\(.owner.id)/\(.name)@\(.id)"'
   ```

   It looks like `octocat@583231/hello-world@1296269`. GitHub puts these numbers in the sign-in of every repository created or renamed after 15 July 2026, and Azure compares the text exactly, capitals included.

## 2. Build the Azure side

Open [Azure Cloud Shell](https://shell.azure.com) in Bash, signed in with the account from above. Terraform and the Azure CLI are already there.

```bash
# The list should include 7.6. If the region isn't supported, pick another one here and in terraform.tfvars.
az functionapp list-flexconsumption-runtimes --location southeastasia --runtime powershell --query '[].version' --output tsv

git clone https://github.com/<owner>/<repository>.git watcher
cd watcher/infra

# Once: a small storage account for Terraform state (no access keys). It shows which tenant you're in and asks first.
./scripts/bootstrap-state.sh southeastasia

cp terraform.tfvars.example terraform.tfvars
nano terraform.tfvars

terraform init -backend-config=backend.hcl
terraform plan -out=watcher.tfplan
terraform apply watcher.tfplan
```

The provider versions are pinned in `.terraform.lock.hcl`, so you get the ones CI tested.

In `terraform.tfvars`:

- `subscription_id`: the subscription to use.
- `github_repository`: only for GitHub Actions, the text you printed in step 1.
- `enable_apple_tokens = true`: only if Intune manages Apple devices. Set it now rather than later: Azure caches a managed identity's access, so a permission added afterwards can take up to a day to arrive.
- `monthly_budget`: in the currency the subscription is billed in. The default of 5 suits dollars. For a subscription billed in rupiah use something like `100000`, and use `0` if it doesn't support budgets.

Cloud Shell forgets its files when the session ends, after 20 minutes without activity. That's fine for the state, which lives in the storage account the script made. Keep a private copy of `terraform.tfvars`, though: you need it for the next change.

## 3. Connect Teams

1. In the Teams channel, open **Workflows** and pick the template **Post to a channel when a webhook request is received**. If you don't see it, create a blank workflow with the trigger **When a Teams webhook request is received** (who can trigger it: **Anyone**) and the action **Post card in a chat or channel**.
2. Copy the workflow's URL. Treat it as a secret: anyone who has it can post in the channel.
3. In Power Automate, add a **co-owner** to the workflow. A workflow belongs to the person who created it and stops when their account is removed.
4. Send a test card, then store the URL. `read -rs` keeps it out of your shell history:

   ```bash
   KV="$(terraform output -raw key_vault_name)"
   read -rsp 'Teams workflow URL: ' TEAMS_URL; echo
   curl -sS -o /dev/null -w '%{http_code}\n' -H 'Content-Type: application/json' "$TEAMS_URL" \
     -d '{"type":"message","attachments":[{"contentType":"application/vnd.microsoft.card.adaptive","content":{"type":"AdaptiveCard","version":"1.4","body":[{"type":"TextBlock","text":"Expiry watcher: test card"}]}}]}'
   az keyvault secret set --vault-name "$KV" --name teams-webhook-url --value "$TEAMS_URL" --output none
   ```

   Look for the test card in the channel. A `202` on its own proves nothing: Teams sends it before the workflow has posted anything.

## 4. Connect Healthchecks.io

Create two checks. Email alerts are on by default.

| Check | Period / grace time | Goes red when | Key Vault secret |
|---|---|---|---|
| `expiry-watcher` | 1 day / 2 hours | The watcher stopped, or a run failed | `heartbeat-url` |
| `expiry-urgent` | 30 days / 1 day | Something has seven days or less left | `urgent-url` |

The second check is the backup for Teams. If the Teams workflow breaks, the watcher can't tell, but this email still arrives. Healthchecks.io sends an email when a check changes colour, so also turn on daily reminders in **Account Settings › Email Reports**. Otherwise a second urgent credential goes unnoticed while the check is already red.

Both only ever receive counts, never names. Copy each ping URL (it looks like `https://hc-ping.com/<uuid>`) and store it:

```bash
read -rsp 'Ping URL of expiry-watcher: ' HC_URL; echo
az keyvault secret set --vault-name "$KV" --name heartbeat-url --value "$HC_URL" --output none
read -rsp 'Ping URL of expiry-urgent: ' URGENT_URL; echo
az keyvault secret set --vault-name "$KV" --name urgent-url --value "$URGENT_URL" --output none
```

The function reads all three URLs at the start of every run, so a new value works from the next run on.

## 5. Deploy the code

**From Cloud Shell**, still in the `infra` folder:

```bash
RG="$(terraform output -raw resource_group_name)"
APP="$(terraform output -raw function_app_name)"
git -C .. archive --format=zip --output /tmp/watcher.zip HEAD:src
az functionapp deployment source config-zip --resource-group "$RG" --name "$APP" --src /tmp/watcher.zip
```

**From GitHub Actions:** run `terraform output github_environment_variables` and add the four values as **repository variables** (not secrets) in **Settings › Secrets and variables › Actions › Variables**. Then run the **deploy** workflow from the Actions tab. From now on every push to `main` that changes `src` is tested and deployed. Until the variables are there, the deploy job is skipped.

## 6. First run

The timer runs at 09:00 Singapore time (01:00 UTC; 08:00 in Batam and Jakarta). To run it now:

```bash
RG="$(terraform output -raw resource_group_name)"
APP="$(terraform output -raw function_app_name)"
KEY="$(az functionapp keys list --name "$APP" --resource-group "$RG" --query masterKey --output tsv)"
curl -sS -X POST "https://$APP.azurewebsites.net/admin/functions/ExpiryWatch" \
  -H "x-functions-key: $KEY" -H 'Content-Type: application/json' -d '{"input":""}'
```

Within a few minutes you should see:

- a card in Teams saying the watcher is now tracking the tenant, with everything that needs attention;
- the `expiry-watcher` check turn green, and `expiry-urgent` green or red;
- the run in Application Insights › Logs: `traces | where message startswith "Checked" | order by timestamp desc`.

**Want a rehearsal first?** Set `dry_run = true` in `terraform.tfvars`, apply, and run it. It reads the tenant and logs the counts, but posts, saves and pings nothing. Then remove the line and apply again. A dry run left on by mistake shows up as a missing heartbeat.

## Updating

```bash
git pull
terraform init -backend-config=backend.hcl
terraform plan -out=watcher.tfplan      # apply it if it shows changes
```

Then repeat step 5. In a new Cloud Shell session, clone again, put your `terraform.tfvars` back and run the bootstrap script again: it only adds what's missing and writes `backend.hcl`.

## For a client's tenant

**Before**

- Get written approval for:
  - `Application.Read.All`, a tenant-wide permission. It's read-only: names and dates of every app's credentials, never the secret values.
  - `DeviceManagementServiceConfig.Read.All`, if the Apple tokens are watched. Microsoft rates it as high privilege.
  - Healthchecks.io, an outside service that receives counts.
- Ask whether these apply, because each one can stop the setup:
  - Azure Policy that limits regions, requires tags, or blocks public network access on storage accounts and Key Vault;
  - Power Platform policies that block the Teams webhook trigger;
  - Conditional Access that blocks device code sign-in.
- Agree who receives the alerts. The Healthchecks.io account belongs on a shared mailbox, and the Teams workflow on a service account with a co-owner.

**During**

- Deploy from Cloud Shell. Don't connect a public repository: its workflow logs are public, and they show the tenant ID, the subscription ID and the app's name.
- Use an account in the client's tenant, and check the tenant name that the bootstrap script prints.
- Keep the client's `terraform.tfvars` and `backend.hcl` out of every public repository.

**After**

- Hand over three things: who acts on a card, which Apple ID renews which Apple token, and this page.

## Looking things up

The names behind every count are in the state table:

```bash
SA="$(terraform output -raw storage_account_name)"
az storage entity query --account-name "$SA" --table-name credstate --auth-mode login --output table \
  --query "items[?Tier && Tier != 'Ok'].{App: DisplayName, Kind: Kind, Name: CredentialName, Tier: Tier, Expires: EndDateTime}"
```

## If something goes wrong

| What you see | Why, and what to do |
|---|---|
| `Audience … is not a supported MSI token audience` | Cloud Shell can't get a token for that service. Run `az login --use-device-code`, then repeat the command. If device code sign-in is blocked, run the same steps on a workstation with Terraform and the Azure CLI. |
| `terraform apply` stops at something it just created (`not found`, `does not exist`) | Azure hadn't caught up yet. Run `plan` and `apply` again: it carries on where it stopped. |
| `Forbidden` when you store a secret | The role that Terraform just gave you takes a few minutes to work. Wait five minutes and repeat. |
| Terraform fails on the budget | The subscription doesn't support budgets. Set `monthly_budget = 0`. |
| `RequestDisallowedByPolicy` | An Azure Policy blocks a resource. The message names the policy: ask its owner for an exemption, or set `location` or `tags` to match. |
| The deploy workflow can't sign in (`AADSTS700213`) | GitHub's identity doesn't match. Compare the subject in the error with `terraform output github_subject`, and correct `github_repository`. |
| The heartbeat check is red | Open the check: the last ping says what failed. The log in Application Insights has the details. |
| `Couldn't read app registrations: … HTTP 403` | The Graph permission isn't active yet, or it was never granted. Give it an hour, then look for the watcher's identity in Entra ID › Enterprise applications (filter: Managed identities) › Permissions. |
| `Couldn't read Apple … HTTP 401`, `403` or `400` | No Intune in this tenant, or the permission was added only recently. The very first run waits until everything can be read; after that, the other checks carry on without it. Set `enable_apple_tokens = false` if there are no Apple devices. |
| The run is fine, but no card | The Teams workflow accepted the message and then failed. Its run history in Power Automate says why. |

## Remove everything

```bash
terraform destroy
az group delete --name rg-expwatch-tfstate
```

`destroy` also removes the Graph permission, purges the Key Vault and deletes everything in the watcher's resource group. The second command deletes the Terraform state, so run it last. Delete the Teams workflow and the two checks by hand.
