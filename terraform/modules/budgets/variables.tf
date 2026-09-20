variable "name_prefix" { type = string }

variable "thresholds_usd" {
  type    = list(number)
  default = [5, 10, 20]
}

variable "notification_email" { type = string }

variable "enable_free_tier_alarm" {
  description = "Alert on the first dollar of spend at all — catches a free-tier allowance quietly running out."
  type        = bool
  default     = true
}
