# Setting it up

About 30–45 minutes, all in a browser. Nothing is installed on your computer.

## What you need

- An Azure subscription where you're an **Owner** (Terraform creates role assignments and registers resource providers).
- The Entra role **Privileged Role Administrator** or **Global Administrator**, to grant the watcher read access to Microsoft Graph. This is the tenant-wide permission, so get sign-off first if the tenant isn't yours.
- A **GitHub** account, a **Teams** channel for alerts, and a free **[Healthchecks.io](https://healthchecks.io)** account.

## 1. Get the code on GitHub

Fork or copy this repository. Then, in the repository's **Settings › Environments**, create an environment named `production`. Under **Deployment branches and tags**, pick **Selected branches and tags** and add `main`. Only jobs in this environment can sign in to Azure, and only from `main`.

## 2. Build the Azure side (Azure Cloud Shell)

Open [Azure Cloud Shell](https://shell.azure.com) in Bash. Terraform and the Azure CLI are already there and already signed in as you.

```bash
git clone https://github.com/<you>/entra-expiry-watcher.git
cd entra-expiry-watcher/infra

# Once: a small storage account for Terraform state (no access keys). Writes backend.hcl.
./scripts/bootstrap-state.sh southeastasia

cp terraform.tfvars.example terraform.tfvars
nano terraform.tfvars          # set subscription_id and github_repository

terraform init -backend-config=backend.hcl
terraform plan -out=watcher.tfplan
terraform apply watcher.tfplan
```

Cloud Shell sessions without a storage account lose their files when they end. That's fine, because the state lives in the storage account the bootstrap script made. If you come back later, clone again and run `terraform init -backend-config=backend.hcl` (re-create `backend.hcl` by running the bootstrap script again: it only adds what's missing).

Commit the `.terraform.lock.hcl` file that `terraform init` creates, so CI uses the same provider versions.

## 3. Tell GitHub where to deploy

```bash
terraform output github_environment_variables
```

Add the four values as **repository variables** (not secrets) in **Settings › Secrets and variables › Actions › Variables**: `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID` and `AZURE_FUNCTIONAPP_NAME`. None of them is a secret: they only say which identity to use, and only jobs in this repository's `production` environment can use that identity. Until they're set, the deploy job is skipped rather than failing.

## 4. Connect Teams

1. In the Teams channel, open **Workflows** and pick the template **Post to a channel when a webhook request is received**. If you don't see it, create a blank workflow with the trigger **When a Teams webhook request is received** (who can trigger it: **Anyone**) and the action **Post card in a chat or channel**.
2. Copy the workflow's URL. Treat it as a secret: anyone who has it can post in the channel.
3. In Power Automate, add a **co-owner** to the workflow. A workflow belongs to the person who created it and stops if their account is removed.
4. Store the URL in Key Vault. `read -rs` keeps it out of your shell history:

```bash
KV="$(terraform output -raw key_vault_name)"
read -rsp 'Teams workflow URL: ' TEAMS_URL; echo
az keyvault secret set --vault-name "$KV" --name teams-webhook-url --value "$TEAMS_URL" --output none
```

## 5. Connect the heartbeat

1. In Healthchecks.io, add a check with **Period 1 day** and **Grace time 2 hours**, and choose how it should reach you (email is on by default).
2. Copy its ping URL (it looks like `https://hc-ping.com/<uuid>`) and store it:

```bash
read -rsp 'Heartbeat ping URL: ' HC_URL; echo
az keyvault secret set --vault-name "$KV" --name heartbeat-url --value "$HC_URL" --output none
```

The function reads both URLs at the start of every run, so a new value takes effect on the next run.

## 6. Deploy

Push to `main`, or run the **deploy** workflow from the Actions tab. It runs the tests, signs in to Azure with OIDC and deploys the `src` folder.

## 7. First run

The timer runs at 09:00 Singapore time (01:00 UTC; 08:00 in Batam and Jakarta). To run it now instead:

```bash
APP="$(terraform output -raw function_app_name)"
RG="$(terraform output -raw resource_group_name)"
KEY="$(az functionapp keys list --name "$APP" --resource-group "$RG" --query masterKey --output tsv)"
curl -sS -X POST "https://$APP.azurewebsites.net/admin/functions/ExpiryWatch" \
  -H "x-functions-key: $KEY" -H 'Content-Type: application/json' -d '{"input":""}'
```

You should see:

- a card in Teams saying the watcher is now tracking the tenant, with how many credentials need attention;
- the Healthchecks.io check turn green;
- the run in Application Insights › Logs: `traces | where message startswith "Checked" | order by timestamp desc`.

## Optional: Apple tokens in Intune

Set `enable_apple_tokens = true` in `terraform.tfvars` and apply again. This grants `DeviceManagementServiceConfig.Read.All` (which Microsoft rates as a high-privilege read) and makes the watcher check the Apple push certificate, ADE tokens and VPP tokens.

## Remove everything

```bash
terraform destroy
az group delete --name rg-tfstate
```

`destroy` also removes the Graph permission and purges the Key Vault.
