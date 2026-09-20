variable "project" {
  description = "Name prefix for every resource. Also the ECS cluster name."
  type        = string
  default     = "autodeployx"
}

variable "environment" {
  description = "Deployment environment. V1 runs a single one; the variable exists so a second is a tfvars file rather than a refactor."
  type        = string
  default     = "production"
}

variable "aws_region" {
  description = "AWS region. ap-south-1 (Mumbai) is closest to the operator."
  type        = string
  default     = "ap-south-1"
}

variable "github_owner" {
  description = "GitHub account that owns the pipeline repo — used to scope the OIDC trust policy."
  type        = string
  default     = "IshaanS0112"
}

variable "github_repo" {
  description = "Repo allowed to assume the deploy role. Scoped as repo:<owner>/<repo>:* in the trust policy."
  type        = string
  default     = "AutoDeployX"
}

variable "github_allowed_refs" {
  description = <<-EOT
    Which refs of the repo may assume the deploy role. Defaults to the main
    branch and the `production` GitHub environment only.

    This is the whole point of OIDC: a pull request from a fork runs with
    `repo:owner/repo:pull_request` as its subject and therefore cannot assume
    this role at all, no matter what its workflow file says.
  EOT
  type        = list(string)
  default = [
    "repo:IshaanS0112/AutoDeployX:ref:refs/heads/main",
    "repo:IshaanS0112/AutoDeployX:environment:production",
  ]
}

variable "operator_cidr" {
  description = <<-EOT
    Your public IP in CIDR form (e.g. "203.0.113.42/32"), for direct psql
    access to RDS during the one-time database bootstrap.

    Leaving this at 0.0.0.0/0 opens the database port to the internet. It is
    still password-protected, but do not do it. `curl -s ifconfig.me` gives you
    the value; re-apply when your address changes.
  EOT
  type        = string

  validation {
    condition     = can(cidrnetmask(var.operator_cidr))
    error_message = "operator_cidr must be valid CIDR notation, e.g. 203.0.113.42/32."
  }
}

variable "budget_thresholds_usd" {
  description = "Monthly cost thresholds that trigger an email alert. Created BEFORE any billable resource."
  type        = list(number)
  default     = [5, 10, 20]
}

variable "budget_notification_email" {
  description = "Where budget alerts go. Required — the alarms are not optional in this project."
  type        = string

  validation {
    condition     = can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.budget_notification_email))
    error_message = "budget_notification_email must be a valid email address."
  }
}

variable "alert_email" {
  description = "Where CloudWatch alarm notifications go. Defaults to the budget address."
  type        = string
  default     = ""
}

# --- Cost levers -----------------------------------------------------------
# Every one of these exists because it moves the monthly bill. See
# docs/cost-breakdown.md for what each is worth.

variable "use_fargate_spot" {
  description = "Run tasks on FARGATE_SPOT (~70% cheaper). Spot tasks can be reclaimed with a 2-minute warning; the service replaces them. Correct for a portfolio deployment, wrong for anything with an SLA."
  type        = bool
  default     = true
}

variable "enable_container_insights" {
  description = "ECS Container Insights. Off by default — it publishes custom metrics that are NOT free-tier and can add several dollars a month on their own."
  type        = bool
  default     = false
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention. 7 days keeps ingestion inside the free tier for this traffic level; `never expire` is how log bills grow quietly."
  type        = number
  default     = 7
}

variable "rds_instance_class" {
  description = "db.t3.micro is free-tier eligible for 12 months from account creation."
  type        = string
  default     = "db.t3.micro"
}

variable "rds_allocated_storage" {
  description = "GB. Free tier covers 20."
  type        = number
  default     = 20
}

variable "rds_deletion_protection" {
  description = "false so `terraform destroy` actually works. Production would be true; this project is torn down between demos on purpose."
  type        = bool
  default     = false
}

variable "rds_backup_retention_days" {
  description = "1 day. Free-tier backup storage is capped at the size of the DB, and 0 would mean no point-in-time recovery at all."
  type        = number
  default     = 1
}

variable "anthropic_api_key" {
  description = <<-EOT
    Optional. Written into Secrets Manager and injected into the task at
    runtime by the ECS agent — never baked into an image and never a plaintext
    value in the task definition.

    Both services degrade gracefully without it: every ratio, Z-score and
    strategy score is computed identically, only the LLM narration falls back
    to a deterministic template. Leave empty and the deployment still works.

    Pass it via TF_VAR_anthropic_api_key, not a committed tfvars file.
  EOT
  type        = string
  default     = ""
  sensitive   = true
}
