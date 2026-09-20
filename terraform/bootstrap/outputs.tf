output "state_bucket" {
  value = aws_s3_bucket.state.id
}

output "lock_table" {
  value = aws_dynamodb_table.lock.name
}

output "backend_config" {
  description = "Paste into terraform/backend.hcl, or let scripts/bootstrap-state.sh write it for you."
  value       = <<-EOT
    bucket         = "${aws_s3_bucket.state.id}"
    key            = "autodeployx/production/terraform.tfstate"
    region         = "${var.aws_region}"
    dynamodb_table = "${aws_dynamodb_table.lock.name}"
    encrypt        = true
  EOT
}
