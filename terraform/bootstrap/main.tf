# ---------------------------------------------------------------------------
# State backend bootstrap. Run ONCE, before the main stack.
#
# The chicken-and-egg: the main stack keeps its state in S3 with a DynamoDB
# lock table, but Terraform cannot create the bucket it is already trying to
# store state in. So this tiny stack creates them with LOCAL state.
#
# That is fine here and only here: it manages two resources, changes roughly
# never, and holds nothing sensitive. Its state file is committed nowhere and
# losing it costs you an `import`, not your infrastructure.
# ---------------------------------------------------------------------------

terraform {
  required_version = ">= 1.6.0"
  required_providers {
    aws    = { source = "hashicorp/aws", version = "~> 5.60" }
    random = { source = "hashicorp/random", version = "~> 3.6" }
  }
  # Local state on purpose. See above.
}

provider "aws" {
  region = var.aws_region
  default_tags {
    tags = {
      Project   = var.project
      ManagedBy = "terraform"
      Purpose   = "terraform-state-backend"
    }
  }
}

# S3 bucket names are globally unique across every AWS account on earth, so
# "autodeployx-tfstate" is long gone. A random suffix makes this work on any
# account without hand-editing a name.
resource "random_id" "suffix" {
  byte_length = 4
}

resource "aws_s3_bucket" "state" {
  bucket = "${var.project}-tfstate-${random_id.suffix.hex}"

  # This bucket is the record of what exists in the account. Deleting it by
  # accident is the worst outcome in this repo, so destroy is blocked and
  # teardown.sh does not touch it.
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration {
    # Every state write keeps the previous version. This is the undo button for
    # a corrupted or truncated state file — you can roll back to the last known
    # good version instead of reconstructing state by hand.
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# State contains resource attributes in plaintext, including things you would
# not want public. This bucket must never be readable by anyone but the account.
resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    id     = "expire-old-state-versions"
    status = "Enabled"
    filter {}

    noncurrent_version_expiration {
      # Keep 90 days of state history. Versioning without expiry means paying
      # to store every state file you have ever written, forever.
      noncurrent_days = 90
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}

resource "aws_dynamodb_table" "lock" {
  name = "${var.project}-tfstate-lock"
  # On-demand: this table sees a handful of writes per apply. Provisioned
  # capacity would cost more than the entire rest of the bootstrap stack.
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "LockID"

  attribute {
    name = "LockID"
    type = "S"
  }

  lifecycle {
    prevent_destroy = true
  }
}
