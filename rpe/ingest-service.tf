# rpe-ingest-service on ECS (ADR-0405). Separate from rpe_app_services: it needs an init container,
# a dedicated DB login, and its actuator on a management port (9084) apart from the webhook port.
# Ingress, when enabled, comes from ingest-front-door.tf (internal ALB + API Gateway VPC link).

locals {
  ingest_port            = 8084 # Razorpay webhook edge
  ingest_management_port = 9084 # actuator, never public (ADR-19)

  # Creates/rotates ingest_role as `rpe` before the app starts. Idempotent; PGPASSWORD supplies the
  # admin login, INGEST_DB_PASSWORD the new role's password. -f - (not -c) so psql interpolates :'var'.
  ingest_bootstrap_script = join("\n", [
    "set -eu",
    "for i in $(seq 1 30); do pg_isready -q && break; sleep 2; done", # wait for Postgres, max ~60s
    "psql -v ON_ERROR_STOP=1 -v ingest_password=\"$INGEST_DB_PASSWORD\" -f - <<'EOSQL'",
    trimspace(file("${path.module}/sql/ingest-role.sql")),
    "EOSQL",
  ])
}

# Webhook HMAC secret. Generated here, then pasted into the Razorpay dashboard when the webhook is
# created. No sentinel default: a known public value would let anyone forge signed webhooks.
resource "random_password" "razorpay_webhook_secret" {
  length  = 40
  special = false
}

resource "aws_ssm_parameter" "razorpay_webhook_secret" {
  name  = "/rpe/razorpay-webhook-secret"
  type  = "SecureString"
  value = random_password.razorpay_webhook_secret.result
}

resource "aws_cloudwatch_log_group" "rpe_ingest" {
  name              = "/rpe/ingest"
  retention_in_days = local.rpe_log_retention_days
}

resource "aws_ecs_task_definition" "rpe_ingest" {
  family                   = "rpe-ingest"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  container_definitions = jsonencode([
    {
      # Init container: reuses the mirrored postgres image for psql. Exits 0 or the task fails.
      name                   = "ingest-bootstrap"
      image                  = "${data.aws_ecr_repository.data_mirror["postgres"].repository_url}:16.3"
      essential              = false
      user                   = "999:999"
      readonlyRootFilesystem = true
      entryPoint             = ["sh", "-c"]
      command                = [local.ingest_bootstrap_script]
      environment = [
        { name = "PGHOST", value = "postgres.rpe.internal" },
        { name = "PGPORT", value = "5432" },
        { name = "PGUSER", value = "rpe" },
        { name = "PGDATABASE", value = "rpe" },
      ]
      secrets = [
        { name = "PGPASSWORD", valueFrom = aws_ssm_parameter.postgres_password.arn },
        { name = "INGEST_DB_PASSWORD", valueFrom = aws_ssm_parameter.ingest_db_password.arn },
      ]
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.rpe_ingest.name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "bootstrap"
        }
      }
    },
    {
      name                   = "ingest"
      image                  = "${data.aws_ecr_repository.app["ingest"].repository_url}:${var.image_tag}"
      essential              = true
      user                   = "1000:1000" # same hardening as rpe_app (E5)
      readonlyRootFilesystem = true
      dependsOn              = [{ containerName = "ingest-bootstrap", condition = "SUCCESS" }]
      portMappings = [
        { containerPort = local.ingest_port, protocol = "tcp" },
        { containerPort = local.ingest_management_port, protocol = "tcp" },
      ]
      environment = [
        { name = "KAFKA_BOOTSTRAP_SERVERS", value = "redpanda.rpe.internal:9092" },
        { name = "DB_URL", value = "jdbc:postgresql://postgres.rpe.internal:5432/rpe?currentSchema=ingest" },
        { name = "DB_USER", value = "ingest_role" }, # dedicated login, ADR-0405
        { name = "HOME", value = "/tmp" },
      ]
      secrets = concat(local.rpe_oauth_secrets, [
        { name = "DB_PASSWORD", valueFrom = aws_ssm_parameter.ingest_db_password.arn },
        { name = "RAZORPAY_WEBHOOK_SECRET", valueFrom = aws_ssm_parameter.razorpay_webhook_secret.arn },
      ])
      linuxParameters = {
        tmpfs = [{ containerPath = "/tmp", size = 64 }]
      }
      # Readiness is on the management port and is permitAll (ADR-19).
      healthCheck = {
        command     = ["CMD-SHELL", "curl -sf http://127.0.0.1:${local.ingest_management_port}/actuator/health/readiness || exit 1"]
        interval    = 15
        timeout     = 5
        retries     = 3
        startPeriod = 90
      }
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.rpe_ingest.name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "ingest"
        }
      }
    },
  ])
}

resource "aws_ecs_service" "rpe_ingest" {
  name            = "rpe-ingest"
  cluster         = data.terraform_remote_state.foundation.outputs.ecs_cluster_id
  task_definition = aws_ecs_task_definition.rpe_ingest.arn
  desired_count   = var.desired_count # keep at 1 when running: the role bootstrap is not race-safe (ADR-0405)
  launch_type     = "FARGATE"

  # Stop-then-start: never two tasks (and two bootstrap runs) at once. A short webhook gap is fine,
  # Razorpay retries.
  deployment_minimum_healthy_percent = 0
  deployment_maximum_percent         = 100

  # Attached only when the front door is on (ADR-0407). Grace covers the JVM and Flyway start.
  health_check_grace_period_seconds = var.enable_ingest ? 120 : null

  dynamic "load_balancer" {
    for_each = var.enable_ingest ? [1] : []
    content {
      target_group_arn = aws_lb_target_group.ingest[0].arn
      container_name   = "ingest"
      container_port   = local.ingest_port
    }
  }

  network_configuration {
    subnets         = local.private_subnet_ids
    security_groups = [aws_security_group.ingest.id]
  }

  service_registries {
    registry_arn = aws_service_discovery_service.rpe["ingest"].arn
  }

  depends_on = [aws_lb_listener_rule.ingest_webhook] # target group must be attached to a listener first
}
