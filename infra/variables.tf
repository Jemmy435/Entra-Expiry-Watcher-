variable "subscription_id" {
  description = "Azure subscription to deploy into."
  type        = string
}

variable "github_repository" {
  description = "Repository allowed to deploy the code, written the way GitHub signs it: owner@owner_id/name@repository_id (docs/setup.md has the command that prints it). Leave it empty to deploy from Cloud Shell only; then nothing in GitHub is trusted."
  type        = string
  default     = ""

  validation {
    condition = (
      var.github_repository == "" ||
      can(regex("^[A-Za-z0-9-]+@[0-9]+/[A-Za-z0-9._-]+@[0-9]+$", var.github_repository)) ||
      can(regex("^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$", var.github_repository))
    )
    error_message = "Use owner@owner_id/name@repository_id, for example octocat@583231/hello-world@1296269, or leave it empty."
  }
}

variable "github_environment" {
  description = "GitHub environment whose jobs may deploy. Only jobs in this environment get an Azure token."
  type        = string
  default     = "production"
}

variable "name" {
  description = "Short lowercase name used in every resource name."
  type        = string
  default     = "expwatch"

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{2,11}$", var.name))
    error_message = "Use 3 to 12 lowercase letters or digits, starting with a letter."
  }
}

variable "location" {
  description = "Azure region. It must offer the Flex Consumption plan (az functionapp list-flexconsumption-locations)."
  type        = string
  default     = "southeastasia"
}

variable "runtime_version" {
  description = "PowerShell version for the function app."
  type        = string
  default     = "7.6"
}

variable "schedule" {
  description = "When the watcher runs, as a six-field NCRONTAB expression in UTC. The default is 01:00 UTC, which is 09:00 in Singapore, every day."
  type        = string
  default     = "0 0 1 * * *"
}

variable "long_lead_days" {
  description = "How many days ahead SAML certificates and Apple tokens get their first warning."
  type        = number
  default     = 60

  validation {
    condition     = var.long_lead_days >= 30 && var.long_lead_days <= 365
    error_message = "Use a number of days from 30 to 365."
  }
}

variable "digest_day" {
  description = "Day of the week for the digest card."
  type        = string
  default     = "Monday"

  validation {
    condition     = contains(["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"], var.digest_day)
    error_message = "Use a day name such as Monday."
  }
}

variable "enable_apple_tokens" {
  description = "Also watch the Apple push certificate, ADE and VPP tokens in Intune. Grants DeviceManagementServiceConfig.Read.All."
  type        = bool
  default     = false
}

variable "dry_run" {
  description = "Rehearsal: read the tenant and log the counts, but post nothing, save nothing and ping nothing."
  type        = bool
  default     = false
}

variable "monthly_budget" {
  description = "Monthly budget for the resource group, in the currency the subscription is billed in. Alerts only; nothing is stopped. Use 0 for no budget, for example if the subscription doesn't support them."
  type        = number
  default     = 5

  validation {
    condition     = var.monthly_budget >= 0
    error_message = "Use 0 or more."
  }
}

variable "budget_alert_emails" {
  description = "Extra addresses for budget alerts. Owners of the resource group are always told."
  type        = list(string)
  default     = []
}

variable "log_daily_cap_gb" {
  description = "Daily cap on log ingestion, in GB, so a logging mistake can't run up the bill."
  type        = number
  default     = 0.5
}

variable "tags" {
  description = "Extra tags for every resource."
  type        = map(string)
  default     = {}
}
