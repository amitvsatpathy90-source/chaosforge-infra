# Repositories are owned by registry/ (ADR-0408); this root only reads them.
# Image pushes are done by CI or a documented manual step.
locals {
  chaosforge_app_images  = ["edge-gateway", "control-plane", "execution-service"]
  chaosforge_data_images = ["postgres", "redis", "redpanda"]
}

data "aws_ecr_repository" "app" {
  for_each = toset(local.chaosforge_app_images)
  name     = "chaosforge/${each.value}"
}

data "aws_ecr_repository" "data_mirror" {
  for_each = toset(local.chaosforge_data_images)
  name     = "chaosforge/mirror/${each.value}"
}

