variable "name_prefix" {
  type = string
}

variable "create_oidc_provider" {
  description = "False if the account already has a GitHub OIDC provider — there can be only one per issuer per account, and a second apply would fail with EntityAlreadyExists."
  type        = bool
  default     = true
}

variable "existing_oidc_provider_arn" {
  description = "Used when create_oidc_provider is false."
  type        = string
  default     = ""
}

variable "allowed_subjects" {
  description = "OIDC `sub` claims permitted to assume the deploy role."
  type        = list(string)
}

variable "ecr_repository_arns" {
  type = list(string)
}

variable "ecs_service_arns" {
  type = list(string)
}

variable "ecs_cluster_arn" {
  type = string
}

variable "secret_arns" {
  description = "Secrets Manager ARNs the execution role may read. Scoped to this project."
  type        = list(string)
}

variable "tags" {
  type    = map(string)
  default = {}
}

variable "migration_task_definition_arns" {
  description = "Family ARNs (with :* for the revision) of the one-off migration task definitions the pipeline may RunTask."
  type        = list(string)
  default     = []
}
