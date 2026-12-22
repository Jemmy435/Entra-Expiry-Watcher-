# Up to two identities, neither with a secret:
# - watcher: what the function runs as. User-assigned, so its Graph permission survives the app being replaced.
# - deploy:  what GitHub Actions signs in as, through a federated credential. It can only deploy code, and it only
#            exists when github_repository is set.

locals {
  deploy_from_github = var.github_repository != ""
}

resource "azurerm_user_assigned_identity" "watcher" {
  name                = "id-${var.name}-watcher"
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  tags                = local.tags
}

resource "azurerm_user_assigned_identity" "deploy" {
  count               = local.deploy_from_github ? 1 : 0
  name                = "id-${var.name}-deploy"
  resource_group_name = azurerm_resource_group.this.name
  location            = azurerm_resource_group.this.location
  tags                = local.tags
}

# GitHub gets a token only for jobs in this repository's chosen environment,
# so pull requests, other branches and forks can't deploy. The subject has to match GitHub's exactly, IDs included.
resource "azurerm_federated_identity_credential" "github" {
  count                     = local.deploy_from_github ? 1 : 0
  name                      = "github-${var.github_environment}"
  user_assigned_identity_id = azurerm_user_assigned_identity.deploy[0].id
  audience                  = ["api://AzureADTokenExchange"]
  issuer                    = "https://token.actions.githubusercontent.com"
  subject                   = "repo:${var.github_repository}:environment:${var.github_environment}"
}

# Better a warning at plan time than a sign-in error at the first deploy.
check "github_repository_has_ids" {
  assert {
    condition     = !local.deploy_from_github || strcontains(var.github_repository, "@")
    error_message = "github_repository has no IDs in it. GitHub adds them to the sign-in of every repository created or renamed after 15 July 2026, and deployments from those would be refused. See docs/setup.md."
  }
}
