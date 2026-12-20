# Long-lived ECR repositories (ADR-0408).

locals {
  chaosforge_tags = { System = "chaosforge" }
  rpe_tags        = { System = "rpe" }
  foundation_tags = { Layer = "foundation" }

  # App repos are IMMUTABLE; mirrors are MUTABLE.
  system_repos = merge(
    { for n in ["edge-gateway", "control-plane", "execution-service"] :
    "chaosforge/${n}" => { mutability = "IMMUTABLE", tags = local.chaosforge_tags } },
    { for n in ["postgres", "redis", "redpanda"] :
    "chaosforge/mirror/${n}" => { mutability = "MUTABLE", tags = local.chaosforge_tags } },
    { for n in ["detection", "relay", "alert", "triage", "ingest"] :
    "rpe/${n}" => { mutability = "IMMUTABLE", tags = local.rpe_tags } },
    { for n in ["postgres", "redis", "redpanda"] :
    "rpe/mirror/${n}" => { mutability = "MUTABLE", tags = local.rpe_tags } },
  )

  # Foundation images are MUTABLE and have no lifecycle policy.
  foundation_repos = {
    for n in ["observability/prometheus", "observability/grafana", "platform/jwks-stub"] :
    n => { mutability = "MUTABLE", tags = local.foundation_tags }
  }

  repos = merge(local.system_repos, local.foundation_repos)
}

resource "aws_ecr_repository" "this" {
  for_each             = local.repos
  name                 = each.key
  image_tag_mutability = each.value.mutability
  tags                 = each.value.tags

  image_scanning_configuration {
    scan_on_push = true
  }

  lifecycle {
    prevent_destroy = true # images survive every teardown
  }
}

# 7-day expiry on untagged layers only — never touches a tagged image.
# Keeps ECR storage cost from growing unbounded across repeated CI builds
# without ever deleting something you might still reference.
resource "aws_ecr_lifecycle_policy" "untagged_cleanup" {
  for_each   = local.system_repos
  repository = aws_ecr_repository.this[each.key].name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Expire untagged images after 7 days"
      selection = {
        tagStatus   = "untagged"
        countType   = "sinceImagePushed"
        countUnit   = "days"
        countNumber = 7
      }
      action = { type = "expire" }
    }]
  })
}
