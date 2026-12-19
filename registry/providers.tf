# System/Layer tags are set per repository.
provider "aws" {
  region = var.aws_region
  default_tags {
    tags = {
      Project   = "chaosforge-platform"
      ManagedBy = "terraform"
    }
  }
}
