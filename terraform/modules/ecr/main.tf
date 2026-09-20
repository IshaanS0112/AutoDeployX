# One ECR repository per container image. Two services × {web, api} = four.
#
# Lifecycle policy matters more than it looks: ECR bills for storage, every
# deploy pushes a new immutable tag, and without expiry a repo that gets pushed
# to twice a day accumulates ~700 images a year. The policy below keeps the
# last 10 tagged images and expires untagged layers after a day.

resource "aws_ecr_repository" "this" {
  for_each = var.repositories

  name = each.key

  # Immutable tags: a given SHA tag can never be overwritten to point at
  # different bytes. This is what makes "roll back to a3f9c21" a meaningful
  # instruction — with mutable tags, the image that tag resolves to today is
  # not necessarily the image it resolved to when it was deployed.
  image_tag_mutability = "IMMUTABLE"

  image_scanning_configuration {
    # Basic scanning is free. Trivy in the pipeline is the gate that fails a
    # build; this is the second look that catches CVEs published AFTER the
    # image was already pushed and deployed.
    scan_on_push = true
  }

  # No KMS key: AES256 is the default, is free, and encrypts at rest. A CMK
  # would add $1/month for no threat-model change on a public portfolio image.
  encryption_configuration {
    encryption_type = "AES256"
  }

  force_delete = var.force_delete

  tags = merge(var.tags, { Name = each.key })
}

resource "aws_ecr_lifecycle_policy" "this" {
  for_each = aws_ecr_repository.this

  repository = each.value.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Expire untagged layers after 1 day"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = 1
        }
        action = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "Keep the last ${var.keep_last_images} images"
        selection = {
          tagStatus   = "any"
          countType   = "imageCountMoreThan"
          countNumber = var.keep_last_images
        }
        action = { type = "expire" }
      },
    ]
  })
}
