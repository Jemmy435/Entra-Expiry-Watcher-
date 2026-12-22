resource "azurerm_service_plan" "this" {
  name                = "asp-${var.name}-${local.suffix}"
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  os_type             = "Linux"
  sku_name            = "FC1"
  tags                = local.tags
}

locals {
  app_settings = {
    # Host storage through the managed identity: no connection string, no account key.
    AzureWebJobsStorage__credential     = "managedidentity"
    AzureWebJobsStorage__clientId       = azurerm_user_assigned_identity.watcher.client_id
    AzureWebJobsStorage__blobServiceUri = azurerm_storage_account.this.primary_blob_endpoint

    APPLICATIONINSIGHTS_CONNECTION_STRING     = azurerm_application_insights.this.connection_string
    APPLICATIONINSIGHTS_AUTHENTICATION_STRING = "ClientId=${azurerm_user_assigned_identity.watcher.client_id};Authorization=AAD"

    WATCH_SCHEDULE              = var.schedule
    WATCHER_IDENTITY_CLIENT_ID  = azurerm_user_assigned_identity.watcher.client_id
    WATCHER_TENANT_ID           = data.azurerm_client_config.current.tenant_id
    WATCHER_STATE_TABLE_URI     = "${azurerm_storage_account.this.primary_table_endpoint}${azurerm_storage_table.state.name}"
    WATCHER_KEY_VAULT_NAME      = azurerm_key_vault.this.name
    WATCHER_LONG_LEAD_DAYS      = tostring(var.long_lead_days)
    WATCHER_DIGEST_DAY          = var.digest_day
    WATCHER_ENABLE_APPLE_TOKENS = tostring(var.enable_apple_tokens)
    WATCHER_DRY_RUN             = tostring(var.dry_run)
  }
}

# The function app is written with azapi rather than azurerm_function_app_flex_consumption: that resource
# always writes an AzureWebJobsStorage connection string (with an empty key when the app uses an identity),
# and the Functions host would read that instead of the identity-based settings above.
resource "azapi_resource" "function_app" {
  type      = "Microsoft.Web/sites@2024-04-01"
  name      = local.function_app_name
  parent_id = azurerm_resource_group.this.id
  location  = azurerm_resource_group.this.location
  tags      = local.tags

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.watcher.id]
  }

  body = {
    kind = "functionapp,linux"
    properties = {
      serverFarmId = azurerm_service_plan.this.id
      httpsOnly    = true
      siteConfig = {
        minTlsVersion = "1.2"
        ftpsState     = "Disabled"
        appSettings   = [for name, value in local.app_settings : { name = name, value = value }]
      }
      functionAppConfig = {
        deployment = {
          storage = {
            type  = "blobContainer"
            value = "${azurerm_storage_account.this.primary_blob_endpoint}${azurerm_storage_container.package.name}"
            authentication = {
              type                           = "UserAssignedIdentity"
              userAssignedIdentityResourceId = azurerm_user_assigned_identity.watcher.id
            }
          }
        }
        scaleAndConcurrency = {
          maximumInstanceCount = 40
          instanceMemoryMB     = 512
        }
        runtime = {
          name    = "powershell"
          version = var.runtime_version
        }
      }
    }
  }

  # Roles first, so the host can reach its storage on the very first start.
  depends_on = [
    azurerm_role_assignment.watcher_blob,
    azurerm_role_assignment.watcher_table,
    azurerm_role_assignment.watcher_telemetry,
    azurerm_role_assignment.watcher_secrets,
  ]
}

# No FTP or basic-auth publishing: deployments go through Entra ID only.
resource "azapi_update_resource" "basic_auth_off" {
  for_each  = toset(["ftp", "scm"])
  type      = "Microsoft.Web/sites/basicPublishingCredentialsPolicies@2024-04-01"
  name      = each.key
  parent_id = azapi_resource.function_app.id

  body = {
    properties = {
      allow = false
    }
  }
}
