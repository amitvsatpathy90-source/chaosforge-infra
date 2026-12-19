# Ingest front door (ADR-0407): API Gateway HTTP API -> VPC link -> internal ALB -> ingest.
# Everything here is off by default. No domain or ACM certificate is needed: the default
# execute-api endpoint terminates TLS for Razorpay.

variable "enable_ingest" {
  description = "Default false. true builds the internal ALB, API Gateway VPC link and HTTP API for the Razorpay webhook (ALB ~$16-20/mo while it exists; API Gateway bills per request)."
  type        = bool
  default     = false
}

locals {
  # API Gateway VPC links are unsupported in use1-az3 (us-east-1). Keep the ALB and the link out of it.
  ingest_alb_subnet_ids = [for id, s in data.aws_subnet.private : id if s.availability_zone_id != "use1-az3"]
}

data "aws_subnet" "private" {
  for_each = var.enable_ingest ? toset(local.private_subnet_ids) : toset([])
  id       = each.value
}

# ── Security groups ─────────────────────────────────────────────────────

resource "aws_security_group" "ingest_alb" {
  count       = var.enable_ingest ? 1 : 0
  name_prefix = "rpe-ingest-alb-"
  vpc_id      = local.vpc_id
  description = "Internal ALB for rpe-ingest. Ingress only from the API Gateway VPC link SG."
}

resource "aws_security_group" "ingest_vpc_link" {
  count       = var.enable_ingest ? 1 : 0
  name_prefix = "rpe-ingest-vpclink-"
  vpc_id      = local.vpc_id
  description = "API Gateway VPC link for rpe-ingest. Egress only to the internal ALB."
}

# HTTP only: the hop runs over the VPC link inside the VPC, not the internet (ADR-0407).
resource "aws_vpc_security_group_ingress_rule" "ingest_alb_from_vpc_link" {
  count                        = var.enable_ingest ? 1 : 0
  security_group_id            = aws_security_group.ingest_alb[0].id
  referenced_security_group_id = aws_security_group.ingest_vpc_link[0].id
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
}

resource "aws_vpc_security_group_egress_rule" "ingest_vpc_link_to_alb" {
  count                        = var.enable_ingest ? 1 : 0
  security_group_id            = aws_security_group.ingest_vpc_link[0].id
  referenced_security_group_id = aws_security_group.ingest_alb[0].id
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
}

resource "aws_vpc_security_group_egress_rule" "ingest_alb_to_ingest" {
  for_each                     = var.enable_ingest ? { app = local.ingest_port, health = local.ingest_management_port } : {}
  security_group_id            = aws_security_group.ingest_alb[0].id
  referenced_security_group_id = aws_security_group.ingest.id
  ip_protocol                  = "tcp"
  from_port                    = each.value
  to_port                      = each.value
}

resource "aws_vpc_security_group_ingress_rule" "ingest_from_alb" {
  for_each                     = var.enable_ingest ? { app = local.ingest_port, health = local.ingest_management_port } : {}
  security_group_id            = aws_security_group.ingest.id
  referenced_security_group_id = aws_security_group.ingest_alb[0].id
  ip_protocol                  = "tcp"
  from_port                    = each.value
  to_port                      = each.value
}

# ── Internal ALB ────────────────────────────────────────────────────────

resource "aws_lb" "ingest" {
  count                      = var.enable_ingest ? 1 : 0
  name                       = "rpe-ingest"
  internal                   = true
  load_balancer_type         = "application"
  security_groups            = [aws_security_group.ingest_alb[0].id]
  subnets                    = local.ingest_alb_subnet_ids
  drop_invalid_header_fields = true

  lifecycle {
    precondition {
      condition     = length(local.ingest_alb_subnet_ids) >= 2
      error_message = "An ALB needs subnets in two AZs, and API Gateway VPC links do not support use1-az3. Fewer than two private subnets remain after excluding it."
    }
  }
}

resource "aws_lb_target_group" "ingest" {
  count                = var.enable_ingest ? 1 : 0
  name                 = "rpe-ingest"
  port                 = local.ingest_port
  protocol             = "HTTP"
  vpc_id               = local.vpc_id
  target_type          = "ip" # awsvpc Fargate
  deregistration_delay = 30   # Razorpay retries, so no long drain

  health_check {
    path                = "/actuator/health/readiness"
    port                = tostring(local.ingest_management_port) # actuator lives on the management port
    matcher             = "200"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }
}

resource "aws_lb_listener" "ingest_http" {
  count             = var.enable_ingest ? 1 : 0
  load_balancer_arn = aws_lb.ingest[0].arn
  port              = 80
  protocol          = "HTTP"

  # Anything but the webhook gets a 404 from the ALB; the app never sees it.
  default_action {
    type = "fixed-response"
    fixed_response {
      content_type = "text/plain"
      message_body = "not found"
      status_code  = "404"
    }
  }
}

resource "aws_lb_listener_rule" "ingest_webhook" {
  count        = var.enable_ingest ? 1 : 0
  listener_arn = aws_lb_listener.ingest_http[0].arn
  priority     = 10

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.ingest[0].arn
  }
  condition {
    path_pattern {
      values = ["/webhooks/razorpay"]
    }
  }
  condition {
    http_request_method {
      values = ["POST"]
    }
  }
}

# ── API Gateway ─────────────────────────────────────────────────────────

# VPC links are immutable: changing subnets or SGs replaces the link.
resource "aws_apigatewayv2_vpc_link" "ingest" {
  count              = var.enable_ingest ? 1 : 0
  name               = "rpe-ingest"
  security_group_ids = [aws_security_group.ingest_vpc_link[0].id]
  subnet_ids         = local.ingest_alb_subnet_ids # same AZs as the ALB
}

resource "aws_apigatewayv2_api" "ingest" {
  count         = var.enable_ingest ? 1 : 0
  name          = "rpe-ingest"
  protocol_type = "HTTP"
  description   = "Razorpay webhook edge for rpe-ingest (ADR-0407)"
}

# HTTP_PROXY passes headers (X-Razorpay-Signature) and the raw body through unchanged.
resource "aws_apigatewayv2_integration" "ingest" {
  count                  = var.enable_ingest ? 1 : 0
  api_id                 = aws_apigatewayv2_api.ingest[0].id
  integration_type       = "HTTP_PROXY"
  integration_method     = "ANY"
  integration_uri        = aws_lb_listener.ingest_http[0].arn
  connection_type        = "VPC_LINK"
  connection_id          = aws_apigatewayv2_vpc_link.ingest[0].id
  payload_format_version = "1.0"
  timeout_milliseconds   = 10000 # Razorpay gives up at 5s
}

# Only this route exists; any other method or path gets a 404 from API Gateway.
resource "aws_apigatewayv2_route" "ingest_webhook" {
  count     = var.enable_ingest ? 1 : 0
  api_id    = aws_apigatewayv2_api.ingest[0].id
  route_key = "POST /webhooks/razorpay"
  target    = "integrations/${aws_apigatewayv2_integration.ingest[0].id}"
}

# Edge access log: the only record of rejected webhooks' status.
resource "aws_cloudwatch_log_group" "ingest_api" {
  count             = var.enable_ingest ? 1 : 0
  name              = "/apigw/rpe-ingest"
  retention_in_days = local.rpe_log_retention_days
}

resource "aws_apigatewayv2_stage" "ingest" {
  count       = var.enable_ingest ? 1 : 0
  api_id      = aws_apigatewayv2_api.ingest[0].id
  name        = "$default" # no stage prefix in the URL
  auto_deploy = true

  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.ingest_api[0].arn
    # No source IP, headers or body: metadata only.
    format = jsonencode({
      requestId     = "$context.requestId"
      time          = "$context.requestTime"
      route         = "$context.routeKey"
      status        = "$context.status"
      backendStatus = "$context.integrationStatus"
      latencyMs     = "$context.integrationLatency"
      agent         = "$context.identity.userAgent"
    })
  }

  depends_on = [aws_apigatewayv2_route.ingest_webhook]
}

output "ingest_webhook_url" {
  description = "Razorpay webhook URL. Null until enable_ingest = true. Paste into the Razorpay dashboard together with /rpe/razorpay-webhook-secret."
  value       = var.enable_ingest ? "${aws_apigatewayv2_api.ingest[0].api_endpoint}/webhooks/razorpay" : null
}
