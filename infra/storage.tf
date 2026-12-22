# One storage account: the function's own files, the deployment package and the state table.
# Shared keys are off, so every request has to come from an Entra identity with a data role.

resource "azurerm_storage_account" "this" {
  name                            = local.storage_name
  resource_group_name             = azurerm_resource_group.this.name
  location                        = azurerm_resource_group.this.location
  account_kind                    = "StorageV2"
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  min_tls_version                 = "TLS1_2"
  https_traffic_only_enabled      = true
  shared_access_key_enabled       = false
  default_to_oauth_authentication = true
  allow_nested_items_to_be_public = false
  local_user_enabled              = false
  tags                            = local.tags
}

resource "azurerm_storage_container" "package" {
  name                  = local.package_container
  storage_account_id    = azurerm_storage_account.this.id
  container_access_type = "private"
}

# The state table, created through Resource Manager. azurerm_storage_table calls the table service itself, and with
# shared keys off that needs a data role, which the person running Terraform doesn't have on a new account.
resource "azapi_resource" "state_table" {
  type      = "Microsoft.Storage/storageAccounts/tableServices/tables@2024-01-01"
  name      = local.state_table
  parent_id = "${azurerm_storage_account.this.id}/tableServices/default"

  body = {
    properties = {}
  }
}

# The Functions host needs Blob Data Owner for its own locks and the deployment package.
resource "azurerm_role_assignment" "watcher_blob" {
  scope                = azurerm_storage_account.this.id
  role_definition_name = "Storage Blob Data Owner"
  principal_id         = azurerm_user_assigned_identity.watcher.principal_id
  principal_type       = "ServicePrincipal"
}

# The watcher's state: scoped to the one table, not the whole account.
resource "azurerm_role_assignment" "watcher_table" {
  scope                = azapi_resource.state_table.id
  role_definition_name = "Storage Table Data Contributor"
  principal_id         = azurerm_user_assigned_identity.watcher.principal_id
  principal_type       = "ServicePrincipal"
}

# Lets whoever runs Terraform look things up in the state table, for example when Teams is down.
resource "azurerm_role_assignment" "operator_table" {
  scope                = azapi_resource.state_table.id
  role_definition_name = "Storage Table Data Reader"
  principal_id         = data.azurerm_client_config.current.object_id
}
