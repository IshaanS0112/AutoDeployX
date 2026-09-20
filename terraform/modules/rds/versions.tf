# Declared per module, not just at the root. A module that does not state its
# own provider requirements will happily be consumed by a root module pinning a
# different major version, and the failure shows up as a confusing attribute
# error rather than a version conflict. tflint enforces this.
terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.60"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}
