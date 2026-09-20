variable "name_prefix" {
  type = string
}

variable "vpc_cidr" {
  type    = string
  default = "10.0.0.0/16"
}

variable "alb_listener_ports" {
  description = "Ports the ALB listens on publicly — one per deployed service."
  type        = list(number)
}

variable "task_ingress_port" {
  description = "Container port the ALB forwards to (nginx)."
  type        = number
  default     = 80
}

variable "operator_cidr" {
  description = "Operator's public IP in CIDR form, for the one-time DB bootstrap."
  type        = string
}

variable "tags" {
  type    = map(string)
  default = {}
}
