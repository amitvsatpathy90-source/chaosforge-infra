# Repositories are owned by registry/ (ADR-0408); this root only reads them.
# Image pushes are done by CI or a documented manual step.
locals {
  rpe_app_images  = ["detection", "relay", "alert", "triage", "ingest"]
  rpe_data_images = ["postgres", "redis", "redpanda"]
}

data "aws_ecr_repository" "app" {
  for_each = toset(local.rpe_app_images)
  name     = "rpe/${each.value}"
}

data "aws_ecr_repository" "data_mirror" {
  for_each = toset(local.rpe_data_images)
  name     = "rpe/mirror/${each.value}"
}

