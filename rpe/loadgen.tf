# One-off k6 load task. Runs inside AWS so latency excludes the operator's internet path.
# Off by default; started by run-task, not a service. Nothing is billed while idle.

variable "enable_loadgen" {
  description = "Default false. true creates the k6 task definition, security group and log group."
  type        = bool
  default     = false
}

variable "loadgen_image" {
  description = "grafana/k6 image pinned by digest, e.g. grafana/k6:2.3.0@sha256:<digest>."
  type        = string
  default     = ""
}

variable "loadgen_script_url" {
  description = "raw.githubusercontent.com URL of k6/webhook-load.js, pinned to a 40-character commit SHA."
  type        = string
  default     = ""
}

resource "aws_security_group" "loadgen" {
  count       = var.enable_loadgen ? 1 : 0
  name_prefix = "rpe-loadgen-"
  vpc_id      = local.vpc_id
  description = "rpe k6 load task. No ingress."
}

# 443 to anywhere: Docker Hub, GitHub and API Gateway have no fixed address ranges.
resource "aws_vpc_security_group_egress_rule" "loadgen_https" {
  count             = var.enable_loadgen ? 1 : 0
  security_group_id = aws_security_group.loadgen[0].id
  cidr_ipv4         = "0.0.0.0/0"
  from_port         = 443
  to_port           = 443
  ip_protocol       = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "loadgen_dns" {
  for_each          = var.enable_loadgen ? toset(["udp", "tcp"]) : toset([])
  security_group_id = aws_security_group.loadgen[0].id
  cidr_ipv4         = local.vpc_cidr
  from_port         = 53
  to_port           = 53
  ip_protocol       = each.value
}

resource "aws_cloudwatch_log_group" "loadgen" {
  count             = var.enable_loadgen ? 1 : 0
  name              = "/rpe/loadgen"
  retention_in_days = local.rpe_log_retention_days
}

resource "aws_ecs_task_definition" "loadgen" {
  count                    = var.enable_loadgen ? 1 : 0
  family                   = "rpe-loadgen"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 1024
  memory                   = 2048
  execution_role_arn       = aws_iam_role.execution.arn

  container_definitions = jsonencode([{
    name      = "k6"
    image     = var.loadgen_image
    essential = true
    # Script fetched at run time from a commit-pinned URL; avoids a copy in this repo.
    command = ["run", var.loadgen_script_url] # image entrypoint is k6
    # Fargate has no k6/results directory; the result goes to stdout only.
    environment = [{ name = "WRITE_RESULT_FILE", value = "false" }]
    # Same SSM secret ingest verifies signatures with; never an environment literal.
    secrets = [{ name = "WEBHOOK_SECRET", valueFrom = aws_ssm_parameter.razorpay_webhook_secret.arn }]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.loadgen[0].name
        "awslogs-region"        = var.aws_region
        "awslogs-stream-prefix" = "k6"
      }
    }
  }])

  lifecycle {
    precondition {
      condition     = can(regex("@sha256:[0-9a-f]{64}$", var.loadgen_image))
      error_message = "loadgen_image must be pinned by digest."
    }
    precondition {
      condition     = can(regex("^https://raw\\.githubusercontent\\.com/[^/]+/[^/]+/[0-9a-f]{40}/k6/webhook-load\\.js$", var.loadgen_script_url))
      error_message = "loadgen_script_url must point at k6/webhook-load.js on a 40-character commit SHA."
    }
  }
}

output "loadgen_cluster_name" {
  value = var.enable_loadgen ? data.terraform_remote_state.foundation.outputs.ecs_cluster_name : null
}

output "loadgen_network_configuration" {
  value = var.enable_loadgen ? jsonencode({ awsvpcConfiguration = {
    subnets        = local.public_subnet_ids
    securityGroups = [aws_security_group.loadgen[0].id]
    assignPublicIp = "ENABLED" # no NAT; public subnet, no ingress
  } }) : null
}
