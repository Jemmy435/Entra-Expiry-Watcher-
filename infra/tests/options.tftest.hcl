# Plans the configuration with fake providers: no Azure and no sign-in needed. It covers what otherwise only shows up
# when someone deploys: what GitHub has to sign in as, and what is left out when an option is off.

mock_provider "azurerm" {
  mock_data "azurerm_client_config" {
    defaults = {
      tenant_id = "99999999-9999-4999-8999-999999999999"
      object_id = "11111111-1111-4111-8111-111111111111"
    }
  }
}

mock_provider "azuread" {
  mock_data "azuread_service_principal" {
    defaults = {
      object_id = "22222222-2222-4222-8222-222222222222"
      app_role_ids = {
        "Application.Read.All"                   = "33333333-3333-4333-8333-333333333331"
        "DeviceManagementServiceConfig.Read.All" = "33333333-3333-4333-8333-333333333332"
      }
    }
  }
}

mock_provider "azapi" {}

variables {
  subscription_id = "00000000-0000-4000-8000-000000000000"
}

run "trusts_nothing_in_github_by_default" {
  command = plan

  assert {
    condition = (
      length(azurerm_user_assigned_identity.deploy) == 0 &&
      length(azurerm_federated_identity_credential.github) == 0 &&
      length(azurerm_role_assignment.deploy_function) == 0
    )
    error_message = "Without github_repository there must be no deploy identity, no trust and no role."
  }

  assert {
    condition     = output.github_environment_variables == null && output.github_subject == null
    error_message = "The GitHub outputs must be empty when GitHub isn't used."
  }

  assert {
    condition     = keys(azuread_app_role_assignment.watcher_graph) == ["Application.Read.All"]
    error_message = "Application.Read.All must be the only Graph permission unless Apple tokens are watched."
  }
}

run "matches_the_way_github_signs_in" {
  command = plan

  variables {
    github_repository = "octocat@583231/hello-world@1296269"
  }

  assert {
    condition     = azurerm_federated_identity_credential.github[0].subject == "repo:octocat@583231/hello-world@1296269:environment:production"
    error_message = "Azure compares the subject exactly, so it needs GitHub's owner and repository IDs."
  }
}

run "warns_when_the_ids_are_missing" {
  command = plan

  variables {
    github_repository = "octocat/hello-world"
  }

  expect_failures = [check.github_repository_has_ids]
}

run "rejects_half_an_identity" {
  command = plan

  variables {
    github_repository = "octocat@583231/hello-world"
  }

  expect_failures = [var.github_repository]
}

run "asks_for_intune_only_for_apple_tokens" {
  command = plan

  variables {
    enable_apple_tokens = true
  }

  assert {
    condition     = keys(azuread_app_role_assignment.watcher_graph) == ["Application.Read.All", "DeviceManagementServiceConfig.Read.All"]
    error_message = "Watching Apple tokens needs the Intune read permission as well."
  }
}

run "can_do_without_a_budget" {
  command = plan

  variables {
    monthly_budget = 0
  }

  assert {
    condition     = length(azurerm_consumption_budget_resource_group.this) == 0
    error_message = "monthly_budget = 0 must leave the budget out, for subscriptions that don't support one."
  }
}
