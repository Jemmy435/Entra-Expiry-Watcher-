data "azurerm_client_config" "current" {}

locals {
  # A stable suffix keeps the globally unique names (storage, Key Vault, function app) unique per subscription.
  suffix = substr(sha1("${var.subscription_id}/${var.name}"), 0, 6)

  function_app_name = "func-${var.name}-${local.suffix}"
  storage_name      = "st${var.name}${local.suffix}"
  key_vault_name    = "kv-${var.name}-${local.suffix}"
  package_container = "app-package"
  state_table       = "credstate"

  tags = merge({ project = "entra-expiry-watcher", managed_by = "terraform" }, var.tags)
}

resource "azurerm_resource_group" "this" {
  name     = "rg-${var.name}"
  location = var.location
  tags     = local.tags
}
