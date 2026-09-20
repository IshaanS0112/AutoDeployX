variable "name_prefix" { type = string }
variable "aws_region" { type = string }
variable "alert_email" { type = string }
variable "alb_arn_suffix" { type = string }
variable "alb_dns_name" { type = string }
variable "cluster_name" { type = string }
variable "rds_identifier" { type = string }

variable "services" {
  description = "service key -> { target_group_arn_suffix, service_name }"
  type = map(object({
    target_group_arn_suffix = string
    service_name            = string
  }))
}

variable "latency_p95_threshold_seconds" {
  description = "2s. Both APIs do synchronous computation and an optional LLM call; below this is comfortable, above it is worth looking at."
  type        = number
  default     = 2
}

variable "tags" {
  type    = map(string)
  default = {}
}
