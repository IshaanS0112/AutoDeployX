#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Step 1 of setup: create the S3 bucket and DynamoDB lock table that hold the
# main stack's state, then write terraform/backend.hcl from the outputs.
#
# Run once per AWS account. See docs/setup.md.
# ---------------------------------------------------------------------------
set -euo pipefail

cd "$(dirname "$0")/.."
REGION="${AWS_REGION:-ap-south-1}"

echo "==> Creating the Terraform state backend (local state, by necessity)"
terraform -chdir=terraform/bootstrap init -input=false
terraform -chdir=terraform/bootstrap apply -auto-approve -input=false -var="aws_region=${REGION}"

BUCKET="$(terraform -chdir=terraform/bootstrap output -raw state_bucket)"
TABLE="$(terraform -chdir=terraform/bootstrap output -raw lock_table)"

cat > terraform/backend.hcl <<EOF
bucket         = "${BUCKET}"
key            = "autodeployx/production/terraform.tfstate"
region         = "${REGION}"
dynamodb_table = "${TABLE}"
encrypt        = true
EOF

echo
echo "Wrote terraform/backend.hcl:"
cat terraform/backend.hcl
echo
echo "Set these as GitHub repository VARIABLES (Settings -> Secrets and variables -> Actions -> Variables):"
echo "  TF_STATE_BUCKET = ${BUCKET}"
echo "  TF_LOCK_TABLE   = ${TABLE}"
echo
echo "Next:"
echo "  cd terraform && terraform init -backend-config=backend.hcl"
