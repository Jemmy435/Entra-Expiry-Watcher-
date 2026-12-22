provider "azurerm" {
  subscription_id = var.subscription_id

  # The storage account has shared keys turned off, so any data-plane call must use Entra ID.
  storage_use_azuread = true

  # Since azurerm 5.0 nothing is registered by default; these are the providers this project uses.
  resource_providers_to_register = [
    "Microsoft.Consumption",
    "Microsoft.Insights",
    "Microsoft.KeyVault",
    "Microsoft.ManagedIdentity",
    "Microsoft.OperationalInsights",
    "Microsoft.Storage",
    "Microsoft.Web",
  ]

  features {
    key_vault {
      purge_soft_delete_on_destroy = true
    }

    # Azure adds an alert rule of its own next to Application Insights. Terraform doesn't know about it, and by default
    # "terraform destroy" would stop at a resource group that isn't empty. This group holds nothing but the watcher.
    resource_group {
      prevent_deletion_if_contains_resources = false
    }
  }
}

provider "azuread" {}

provider "azapi" {
  subscription_id = var.subscription_id
}
