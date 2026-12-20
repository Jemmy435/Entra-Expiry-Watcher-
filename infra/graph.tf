# Microsoft Graph application permissions for the watcher identity. This is the admin consent:
# applying it needs Privileged Role Administrator or Global Administrator in Entra ID.

data "azuread_service_principal" "msgraph" {
  client_id = "00000003-0000-0000-c000-000000000000"
}

locals {
  graph_roles = concat(
    ["Application.Read.All"],
    var.enable_apple_tokens ? ["DeviceManagementServiceConfig.Read.All"] : [],
  )
}

resource "azuread_app_role_assignment" "watcher_graph" {
  for_each            = toset(local.graph_roles)
  app_role_id         = data.azuread_service_principal.msgraph.app_role_ids[each.value]
  principal_object_id = azurerm_user_assigned_identity.watcher.principal_id
  resource_object_id  = data.azuread_service_principal.msgraph.object_id
}
