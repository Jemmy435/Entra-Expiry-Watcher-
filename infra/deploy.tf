# GitHub's deploy identity can deploy to this one function app and do nothing else.
resource "azurerm_role_assignment" "deploy_function" {
  count                = local.deploy_from_github ? 1 : 0
  scope                = azapi_resource.function_app.id
  role_definition_name = "Website Contributor"
  principal_id         = azurerm_user_assigned_identity.deploy[0].principal_id
  principal_type       = "ServicePrincipal"
}
