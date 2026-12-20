# One-off, read-only check of one k6 run, from inside the VPC.
# Apply only creates the definition; an operator starts each run.
resource "aws_security_group" "verify" {
  name_prefix = "rpe-verify-"
  vpc_id      = local.vpc_id
  description = "rpe verification task. No ingress."
}

# Data ports opened to this task only.
locals {
  verify_targets = {
    postgres = { sg = aws_security_group.postgres.id, port = 5432 }
    redis    = { sg = aws_security_group.redis.id, port = 6379 }
    redpanda = { sg = aws_security_group.redpanda.id, port = 9092 }
  }
}

resource "aws_vpc_security_group_ingress_rule" "from_verify" {
  for_each                     = local.verify_targets
  security_group_id            = each.value.sg
  referenced_security_group_id = aws_security_group.verify.id
  from_port                    = each.value.port
  to_port                      = each.value.port
  ip_protocol                  = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "verify_to_data" {
  for_each                     = local.verify_targets
  security_group_id            = aws_security_group.verify.id
  referenced_security_group_id = each.value.sg
  from_port                    = each.value.port
  to_port                      = each.value.port
  ip_protocol                  = "tcp"
}

resource "aws_cloudwatch_log_group" "verify" {
  name              = "/rpe/verify"
  retention_in_days = local.rpe_log_retention_days
}

# Order: redis, redpanda, postgres. Order enforced by COMPLETE, not success.
# A failed check never hides later ones; run-verify.sh reads exit codes.
# Uses the rpe database login; queries are SELECT only.
resource "aws_ecs_task_definition" "verify" {
  family                   = "rpe-verify"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 512
  memory                   = 1024
  execution_role_arn       = aws_iam_role.execution.arn

  container_definitions = jsonencode([
    for c in [
      { name = "redis", image = "redis", tag = "7.2.5", essential = false, after = null, secrets = [] },
      { name = "redpanda", image = "redpanda", tag = "v24.1.11", essential = false, after = "redis", secrets = [] },
      { name = "postgres", image = "postgres", tag = "16.3", essential = true, after = "redpanda",
      secrets = [{ name = "PGPASSWORD", valueFrom = aws_ssm_parameter.postgres_password.arn }] },
      ] : {
      name         = c.name
      image        = "${data.aws_ecr_repository.data_mirror[c.image].repository_url}:${c.tag}"
      essential    = c.essential
      entryPoint   = ["/bin/sh", "-c"]
      command      = [file("${path.module}/verify/${c.name}.sh")]
      secrets      = c.secrets
      startTimeout = 120 # how long dependents wait for this container
      dependsOn    = c.after == null ? [] : [{ containerName = c.after, condition = "COMPLETE" }]
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.verify.name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = c.name
        }
      }
    }
  ])
}

# Inputs for run-task, read by run-verify.sh.
output "verify_cluster_name" {
  value = data.terraform_remote_state.foundation.outputs.ecs_cluster_name
}

output "verify_network_configuration" {
  value = jsonencode({ awsvpcConfiguration = {
    subnets        = local.private_subnet_ids
    securityGroups = [aws_security_group.verify.id]
    assignPublicIp = "DISABLED"
  } })
}
