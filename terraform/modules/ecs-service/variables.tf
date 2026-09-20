variable "name_prefix" { type = string }
variable "service_key" { type = string }
variable "aws_region" { type = string }
variable "cluster_arn" { type = string }
variable "subnet_ids" { type = list(string) }
variable "security_group_id" { type = string }
variable "target_group_arn" { type = string }
variable "execution_role_arn" { type = string }
variable "task_role_arn" { type = string }
variable "api_image_repository" { type = string }
variable "web_image_repository" { type = string }
variable "database_url_secret_arn" { type = string }
variable "public_url" { type = string }

variable "image_tag" {
  description = "Git SHA. Only the INITIAL tag Terraform deploys — after that the pipeline owns it (see the lifecycle block)."
  type        = string
  default     = "bootstrap"
}

variable "anthropic_secret_arn" {
  type    = string
  default = ""
}

variable "extra_environment" {
  type    = map(string)
  default = {}
}

variable "task_cpu" {
  type    = number
  default = 512
}

variable "task_memory" {
  type    = number
  default = 1024
}

variable "desired_count" {
  type    = number
  default = 1
}

variable "use_fargate_spot" {
  type    = bool
  default = true
}

variable "log_retention_days" {
  type    = number
  default = 7
}

variable "tags" {
  type    = map(string)
  default = {}
}

variable "assign_public_ip" {
  description = "True in a public subnet (the default topology), false once private subnets give the task another route to ECR."
  type        = bool
  default     = true
}
