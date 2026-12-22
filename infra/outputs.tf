output "resource_group_name" {
  value = azurerm_resource_group.this.name
}

output "function_app_name" {
  value = azapi_resource.function_app.name
}

output "key_vault_name" {
  value = azurerm_key_vault.this.name
}

output "storage_account_name" {
  value = azurerm_storage_account.this.name
}

output "watcher_principal_id" {
  description = "Object ID of the watcher identity, for checking its Graph permission in Entra ID."
  value       = azurerm_user_assigned_identity.watcher.principal_id
}

output "github_environment_variables" {
  description = "Add these as GitHub repository variables (Settings > Secrets and variables > Actions > Variables). None of them is a secret, but the logs of a public repository show them. Null when GitHub isn't used."
  value = local.deploy_from_github ? {
    AZURE_CLIENT_ID        = azurerm_user_assigned_identity.deploy[0].client_id
    AZURE_TENANT_ID        = data.azurerm_client_config.current.tenant_id
    AZURE_SUBSCRIPTION_ID  = var.subscription_id
    AZURE_FUNCTIONAPP_NAME = azapi_resource.function_app.name
  } : null
}

output "github_subject" {
  description = "What Azure expects GitHub to sign in as. If the deploy job's sign-in fails, compare this with the subject in the error."
  value       = one(azurerm_federated_identity_credential.github[*].subject)
}
