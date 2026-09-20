# Remote state in S3 with a DynamoDB lock table.
#
# Why not local state:
#   - Local state lives on one laptop. Lose the laptop, lose the only record of
#     what exists in the account, and `terraform destroy` can no longer clean up
#     — you are down to deleting resources by hand in the console.
#   - It cannot be shared. A second operator (or GitHub Actions) plans against
#     an empty state and proposes to create everything that already exists.
#   - It has no locking. Two `apply`s running at once interleave writes and
#     leave the state file describing infrastructure that does not exist.
#
# The DynamoDB table is what makes the third one impossible: Terraform takes a
# lock item before writing and refuses to start if one is already held.
#
# Chicken-and-egg: the bucket and table must exist before this backend can be
# initialised. terraform/bootstrap/ creates them with LOCAL state — a ~5-line
# stack that changes maybe once a year and holds nothing sensitive.
#
# The values are filled in by `scripts/bootstrap-state.sh`, which writes
# backend.hcl from the bootstrap outputs. Then:
#   terraform init -backend-config=backend.hcl
terraform {
  backend "s3" {
    key     = "autodeployx/production/terraform.tfstate"
    encrypt = true
    # bucket, region and dynamodb_table come from -backend-config=backend.hcl.
    # They are deliberately NOT hardcoded here: the bucket name has to be
    # globally unique, so it carries an account-specific suffix.
  }
}
