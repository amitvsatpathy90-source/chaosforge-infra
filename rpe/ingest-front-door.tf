# Ingest front door (ADR-0406): CloudFront default domain -> VPC origin -> internal ALB -> ingest.
# Everything here is off by default. No domain or ACM certificate is needed: the *.cloudfront.net
# default certificate terminates TLS for Razorpay.

variable "enable_ingest" {
  description = "Default false. true builds the internal ALB, CloudFront VPC origin and distribution for the Razorpay webhook (ALB ~$16-20/mo while it exists; VPC origin can take ~15 min to deploy)."
  type        = bool
  default     = false
}

locals {
  # CloudFront VPC origins are unsupported in use1-az3 (us-east-1). Keep the ALB out of it.
  ingest_alb_subnet_ids = [for id, s in data.aws_subnet.private : id if s.availability_zone_id != "use1-az3"]
}

data "aws_subnet" "private" {
  for_each = var.enable_ingest ? toset(local.private_subnet_ids) : toset([])
  id       = each.value
}

data "aws_ec2_managed_prefix_list" "cloudfront_origin_facing" {
  count = var.enable_ingest ? 1 : 0
  name  = "com.amazonaws.global.cloudfront.origin-facing"
}

data "aws_cloudfront_cache_policy" "caching_disabled" {
  count = var.enable_ingest ? 1 : 0
  name  = "Managed-CachingDisabled"
}

# Forwards every viewer header (X-Razorpay-Signature included) except Host. The body is always sent.
data "aws_cloudfront_origin_request_policy" "all_viewer_except_host" {
  count = var.enable_ingest ? 1 : 0
  name  = "Managed-AllViewerExceptHostHeader"
}

# ── Security groups ─────────────────────────────────────────────────────

resource "aws_security_group" "ingest_alb" {
  count       = var.enable_ingest ? 1 : 0
  name_prefix = "rpe-ingest-alb-"
  vpc_id      = local.vpc_id
  description = "Internal ALB for rpe-ingest. Ingress only from CloudFront's origin-facing prefix list."
}

# HTTP only: the hop runs over the private VPC-origin path, not the internet (ADR-0406).
resource "aws_vpc_security_group_ingress_rule" "ingest_alb_from_cloudfront" {
  count             = var.enable_ingest ? 1 : 0
  security_group_id = aws_security_group.ingest_alb[0].id
  prefix_list_id    = data.aws_ec2_managed_prefix_list.cloudfront_origin_facing[0].id
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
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
      error_message = "An ALB needs subnets in two AZs, and CloudFront VPC origins do not support use1-az3. Fewer than two private subnets remain after excluding it."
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

# ── CloudFront ──────────────────────────────────────────────────────────

resource "aws_cloudfront_vpc_origin" "ingest" {
  count = var.enable_ingest ? 1 : 0

  vpc_origin_endpoint_config {
    name                   = "rpe-ingest"
    arn                    = aws_lb.ingest[0].arn
    http_port              = 80
    https_port             = 443
    origin_protocol_policy = "http-only"

    origin_ssl_protocols {
      items    = ["TLSv1.2"]
      quantity = 1
    }
  }
}

resource "aws_cloudfront_distribution" "ingest" {
  count           = var.enable_ingest ? 1 : 0
  enabled         = true
  comment         = "rpe-ingest Razorpay webhook (ADR-0406)"
  http_version    = "http2"
  is_ipv6_enabled = true
  price_class     = "PriceClass_100"

  origin {
    origin_id   = "ingest-alb"
    domain_name = aws_lb.ingest[0].dns_name

    vpc_origin_config {
      vpc_origin_id            = aws_cloudfront_vpc_origin.ingest[0].id
      origin_read_timeout      = 10 # Razorpay gives up at 5s
      origin_keepalive_timeout = 5
    }
  }

  default_cache_behavior {
    target_origin_id         = "ingest-alb"
    viewer_protocol_policy   = "https-only" # webhooks do not follow redirects reliably
    allowed_methods          = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods           = ["GET", "HEAD"]
    cache_policy_id          = data.aws_cloudfront_cache_policy.caching_disabled[0].id
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer_except_host[0].id
    compress                 = false # never touch the signed body
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    cloudfront_default_certificate = true
  }
}

output "ingest_webhook_url" {
  description = "Razorpay webhook URL. Null until enable_ingest = true. Paste into the Razorpay dashboard together with /rpe/razorpay-webhook-secret."
  value       = var.enable_ingest ? "https://${aws_cloudfront_distribution.ingest[0].domain_name}/webhooks/razorpay" : null
}
