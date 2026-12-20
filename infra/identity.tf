# Two identities, neither with a secret:
# - watcher: what the function runs as. User-assigned, so its Graph permission survives the app being replaced.
# - deploy:  what GitHub Actions signs in as, through a federated credential. It can only deploy code.

resource "azurerm_user_assigned_identity" "watcher" {
  name                = "id-${var.name}-watcher"
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  tags                = local.tags
}

resource "azurerm_user_assigned_identity" "deploy" {
  name                = "id-${var.name}-deploy"
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  tags                = local.tags
}

# GitHub gets a token only for jobs in this repository's chosen environment,
# so pull requests, other branches and forks can't deploy.
resource "azurerm_federated_identity_credential" "github" {
  name                      = "github-${var.github_environment}"
  user_assigned_identity_id = azurerm_user_assigned_identity.deploy.id
  audience                  = ["api://AzureADTokenExchange"]
  issuer                    = "https://token.actions.githubusercontent.com"
  subject                   = "repo:${var.github_repository}:environment:${var.github_environment}"
}
