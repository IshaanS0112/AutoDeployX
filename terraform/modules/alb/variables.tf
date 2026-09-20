variable "name_prefix" { type = string }
variable "vpc_id" { type = string }
variable "subnet_ids" { type = list(string) }
variable "security_group_id" { type = string }

variable "services" {
  description = "service key -> { listener_port, health_path }"
  type = map(object({
    listener_port = number
    health_path   = string
  }))
}

variable "target_port" {
  description = "Container port registered in the target group (nginx)."
  type        = number
  default     = 80
}

variable "tags" {
  type    = map(string)
  default = {}
}
