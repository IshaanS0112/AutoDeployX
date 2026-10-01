# Remote state in S3 with a DynamoDB lock table.
terraform {
  backend "s3" {
    key     = "autodeployx/production/terraform.tfstate"
    encrypt = true
    # bucket, region and dynamodb_table come from -backend-config=backend.hcl.
  }
}
