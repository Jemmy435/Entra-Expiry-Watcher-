#!/usr/bin/env bash
# One-time: creates a small storage account for Terraform state, with access keys turned off,
# gives you access to it, and writes backend.hcl for "terraform init".
# Run it in Azure Cloud Shell (Bash) from the infra folder:  ./scripts/bootstrap-state.sh [region]
set -euo pipefail

LOCATION="${1:-southeastasia}"
RESOURCE_GROUP="rg-expwatch-tfstate" # its own group, so removing it can't touch anyone else's Terraform state
SUBSCRIPTION_ID="$(az account show --query id --output tsv)"
SUFFIX="$(printf '%s' "$SUBSCRIPTION_ID" | sha1sum | cut -c1-8)"
ACCOUNT="stexpwatchtf${SUFFIX}"

echo "You are about to work in:"
az account show --query "{tenant: tenantDefaultDomain, tenantId: tenantId, subscription: name, subscriptionId: id, account: user.name}" --output yaml
read -rp "Is this the right tenant and subscription? [y/N] " REPLY
case "$REPLY" in
  y | Y | yes) ;;
  *)
    echo "Stopped. Choose another one with: az account set --subscription <id>" >&2
    exit 1
    ;;
esac
echo "Creating $ACCOUNT in $RESOURCE_GROUP ($LOCATION)"

az group create --name "$RESOURCE_GROUP" --location "$LOCATION" --output none
az storage account create \
  --name "$ACCOUNT" \
  --resource-group "$RESOURCE_GROUP" \
  --location "$LOCATION" \
  --sku Standard_LRS \
  --kind StorageV2 \
  --min-tls-version TLS1_2 \
  --allow-blob-public-access false \
  --allow-shared-key-access false \
  --output none

# Versioning and soft delete, so a bad state write can be rolled back.
az storage account blob-service-properties update \
  --account-name "$ACCOUNT" \
  --resource-group "$RESOURCE_GROUP" \
  --enable-versioning true \
  --enable-delete-retention true \
  --delete-retention-days 14 \
  --output none

ACCOUNT_ID="$(az storage account show --name "$ACCOUNT" --resource-group "$RESOURCE_GROUP" --query id --output tsv)"
ME="$(az ad signed-in-user show --query id --output tsv)"
EXISTING="$(az role assignment list --assignee "$ME" --role "Storage Blob Data Contributor" --scope "$ACCOUNT_ID" --query '[0].id' --output tsv)"
if [ -z "$EXISTING" ]; then
  az role assignment create \
    --assignee-object-id "$ME" \
    --assignee-principal-type User \
    --role "Storage Blob Data Contributor" \
    --scope "$ACCOUNT_ID" \
    --output none
fi

echo "Waiting for the new role to take effect (can take a minute)..."
for attempt in $(seq 1 18); do
  if ERROR="$(az storage container create --name tfstate --account-name "$ACCOUNT" --auth-mode login --output none 2>&1)"; then
    break
  fi
  if [[ "$ERROR" == *"supported MSI token audience"* ]]; then
    echo "$ERROR" >&2
    echo "Cloud Shell can't sign in to storage by itself. Run: az login --use-device-code   and then this script again." >&2
    exit 1
  fi
  if [ "$attempt" -eq 18 ]; then
    echo "$ERROR" >&2
    echo "Couldn't create the tfstate container. If the message above is about permissions, wait a few minutes and run this script again." >&2
    exit 1
  fi
  sleep 10
done

cat > backend.hcl <<EOF
resource_group_name  = "$RESOURCE_GROUP"
storage_account_name = "$ACCOUNT"
container_name       = "tfstate"
key                  = "entra-expiry-watcher.tfstate"
use_azuread_auth     = true
EOF

echo "Wrote backend.hcl. Next: terraform init -backend-config=backend.hcl"
