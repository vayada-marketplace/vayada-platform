locals {
  base_target_groups = {
    booking-backend = {
      name         = "booking-backend-tg"
      port         = 8001
      health_check = "/health"
    }
    booking-frontend = {
      name         = "booking-frontend-tg"
      port         = 3002
      health_check = "/en"
    }
    booking-admin = {
      name         = "booking-admin-tg"
      port         = 3003
      health_check = "/"
    }
    pms-backend = {
      name         = "pms-backend-tg"
      port         = 8002
      health_check = "/health"
    }
    pms-frontend = {
      name         = "pms-frontend-tg"
      port         = 3004
      health_check = "/"
    }
    next-target-backend = {
      name         = "next-target-backend-tg"
      port         = 8003
      health_check = "/health"
      # VAY-2084: a stopped next-api task held its slot for the default 300s drain, which
      # delayed the replacement by about 4 minutes. Requests are short, so 30s is enough.
      deregistration_delay = 30
    }
    next-pms-frontend = {
      name         = "next-pms-frontend-tg"
      port         = 3004
      health_check = "/"
    }
    next-booking-frontend = {
      name         = "next-booking-front-tg"
      port         = 3002
      health_check = "/en"
    }
    next-booking-admin = {
      name         = "next-booking-admin-tg"
      port         = 3003
      health_check = "/"
    }
    next-marketplace-admin = {
      name         = "next-mkt-admin-tg"
      port         = 3001
      health_check = "/"
    }
  }

  staging_pms_target_groups = var.enable_staging_pms_runtime ? {
    staging-pms-backend = {
      name         = "staging-pms-backend-tg"
      port         = 8002
      health_check = "/health"
    }
  } : {}

  target_groups = merge(local.base_target_groups, local.staging_pms_target_groups)

  # VAY-2259: the old Python Marketplace (api.vayada.com, admin.vayada.com and the
  # app.vayada.com App Runner frontend) is switched off. Temporary (302) redirects, so
  # browsers don't cache them, and the query is dropped. The retired API answers 410.
  legacy_marketplace_api_retired = {
    status_code  = "410"
    content_type = "application/json"
    message_body = jsonencode({ detail = "This Vayada API has been retired." })
  }

  base_listener_rules = {
    booking-admin = {
      priority     = 10
      host         = "admin.booking.vayada.com"
      target_group = "booking-admin"
    }
    admin = {
      priority = 15
      host     = "admin.vayada.com"
      redirect = { host = "next-admin.vayada.com", path = "/" }
    }
    # VAY-2669: www.vayada.com is a DNS-only CNAME to this load balancer. With no rule of its own it
    # fell to the catch-all (99) and showed an empty booking page, or a 404 for old links. Every www
    # request goes to the landing for good (301), keeping path and query, so the landing's own
    # redirects (such as /hotel-creator-network) then apply.
    www = {
      priority = 16
      host     = "www.vayada.com"
      redirect = { host = "vayada.com", path = "/#{path}", query = "#{query}", status_code = "HTTP_301" }
    }
    booking-api = {
      priority     = 20
      host         = "booking-api.vayada.com"
      target_group = "booking-backend"
    }
    marketplace-api = {
      priority       = 25
      host           = "api.vayada.com"
      fixed_response = local.legacy_marketplace_api_retired
    }
    # The old PMS and old Booking Admin still link here (setup, app switcher). Their
    # sessions don't carry over, so hotels land on Booking Admin's setup or log-in page.
    legacy-marketplace-app-setup = {
      priority = 26
      host     = "app.vayada.com"
      paths    = ["/setup", "/setup/*"]
      redirect = { host = "next-booking-admin.vayada.com", path = "/setup" }
    }
    legacy-marketplace-app = {
      priority = 27
      host     = "app.vayada.com"
      redirect = { host = "next-booking-admin.vayada.com", path = "/login" }
    }
    pms-api = {
      priority     = 30
      host         = "pms-api.vayada.com"
      target_group = "pms-backend"
    }
    pms-frontend = {
      priority     = 40
      host         = "pms.vayada.com"
      target_group = "pms-frontend"
    }
    booking-root = {
      priority     = 46
      host         = "booking.vayada.com"
      target_group = "booking-frontend"
    }
    next-api = {
      priority     = 48
      host         = "next-api.vayada.com"
      target_group = "next-target-backend"
    }
    next-pms-frontend = {
      priority     = 49
      host         = "next-pms.vayada.com"
      target_group = "next-pms-frontend"
    }
    next-admin = {
      priority     = 51
      host         = "next-admin.vayada.com"
      target_group = "next-marketplace-admin"
    }
    next-booking-admin = {
      priority     = 52
      host         = "next-booking-admin.vayada.com"
      target_group = "next-booking-admin"
    }
    next-booking = {
      priority     = 53
      host         = "next-booking.vayada.com"
      target_group = "next-booking-frontend"
    }
    next-booking-wildcard = {
      priority     = 54
      host         = "*.next-booking.vayada.com"
      target_group = "next-booking-frontend"
    }
    booking-frontend = {
      priority     = 50
      host         = "*.booking.vayada.com"
      target_group = "booking-frontend"
    }
    # VAY-2515: the MCP address AI apps connect to (https://mcp.vayada.com/mcp). Only the MCP path
    # and its sign-in metadata (RFC 9728) reach next-api, which checks the host again and keeps
    # /mcp off until its MCP settings are set. Every other path on this host answers 404 here.
    mcp = {
      priority     = 55
      host         = "mcp.vayada.com"
      paths        = ["/mcp", "/.well-known/oauth-protected-resource", "/.well-known/oauth-protected-resource/mcp"]
      target_group = "next-target-backend"
    }
    mcp-other = {
      priority = 56
      host     = "mcp.vayada.com"
      fixed_response = {
        status_code  = "404"
        content_type = "application/json"
        message_body = jsonencode({ error = "not_found" })
      }
    }
  }

  staging_pms_listener_rules = var.enable_staging_pms_runtime ? {
    staging-pms-api = {
      priority     = 35
      host         = "staging-pms-api.vayada.com"
      target_group = "staging-pms-backend"
    }
  } : {}

  listener_rules = merge(
    local.base_listener_rules,
    local.staging_pms_listener_rules,
    local.booking_pause_listener_rules,
    local.next_booking_host_redirect_listener_rules,
    local.legacy_booking_custom_domain_listener_rules,
    local.legacy_booking_admin_custom_domain_freeze_rules,
  )
}

resource "aws_lb_target_group" "services" {
  for_each = local.target_groups

  name                 = each.value.name
  port                 = each.value.port
  protocol             = "HTTP"
  vpc_id               = var.vpc_id
  target_type          = "ip"
  deregistration_delay = try(each.value.deregistration_delay, 300)

  health_check {
    enabled             = true
    healthy_threshold   = 3
    unhealthy_threshold = 3
    timeout             = 5
    interval            = 30
    path                = each.value.health_check
    protocol            = "HTTP"
    matcher             = "200-399"
  }

  tags = {
    Name = each.value.name
  }
}

resource "aws_lb_listener_rule" "services" {
  for_each = local.listener_rules

  listener_arn = data.aws_lb_listener.https.arn
  priority     = each.value.priority

  dynamic "action" {
    for_each = try(each.value.target_group, null) == null ? [] : [each.value.target_group]

    content {
      type             = "forward"
      target_group_arn = aws_lb_target_group.services[action.value].arn
    }
  }

  dynamic "action" {
    for_each = try(each.value.redirect, null) == null ? [] : [each.value.redirect]

    content {
      type = "redirect"

      redirect {
        protocol    = "HTTPS"
        port        = "443"
        host        = action.value.host
        path        = action.value.path
        query       = try(action.value.query, "")
        status_code = try(action.value.status_code, "HTTP_302")
      }
    }
  }

  dynamic "action" {
    for_each = try(each.value.fixed_response, null) == null ? [] : [each.value.fixed_response]

    content {
      type = "fixed-response"

      fixed_response {
        content_type = action.value.content_type
        message_body = action.value.message_body
        status_code  = action.value.status_code
      }
    }
  }

  # One host, or (VAY-2579) a list of up to 5 hosts.
  condition {
    host_header {
      values = try(each.value.hosts, [each.value.host])
    }
  }

  # VAY-2579: only these request methods, when set.
  dynamic "condition" {
    for_each = try(each.value.methods, null) == null ? [] : [each.value.methods]

    content {
      http_request_method {
        values = condition.value
      }
    }
  }

  dynamic "condition" {
    for_each = try(each.value.paths, null) == null ? [] : [each.value.paths]

    content {
      path_pattern {
        values = condition.value
      }
    }
  }

  tags = {
    Name = each.key
  }

  lifecycle {
    precondition {
      condition     = length(local.legacy_booking_custom_domain_overlaps) == 0
      error_message = "legacy_booking_custom_domains must not repeat a host from next_booking_host_redirects: ${join(", ", sort(tolist(local.legacy_booking_custom_domain_overlaps)))}."
    }
  }
}

# Catch-all: every host no rule names, in practice a hotel's own domain (Cloudflare for SaaS), reaches
# the NEW booking frontend (VAY-2579 step 4). It shows the hotel whose verified domain it is, and
# "domain not configured" for any other. The old system's hotel domains have rules of their own to the
# old booking frontend (legacy_booking_domains.tf, 90-98), which must exist before this points here.
# The resource keeps its name, so the change is an in-place update of one rule.
resource "aws_lb_listener_rule" "default_booking_frontend" {
  listener_arn = data.aws_lb_listener.https.arn
  priority     = 99

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.services["next-booking-frontend"].arn
  }

  lifecycle {
    precondition {
      condition     = length(local.legacy_booking_custom_domain_hosts) > 0
      error_message = "The catch-all goes to the new booking frontend only while the old system's hotel domains are named in legacy_booking_custom_domains (VAY-2579)."
    }
  }

  # Match everything not caught by higher-priority rules
  condition {
    path_pattern {
      values = ["/*"]
    }
  }

  tags = {
    Name = "default-custom-domains"
  }
}

# VAY-1362 waves (infra/legacy_wave_cutover.tf): none unless go-day sets the inputs.
resource "aws_lb_listener_rule" "legacy_booking_block" {
  for_each = local.legacy_booking_block_rules

  listener_arn = data.aws_lb_listener.https.arn
  priority     = each.value.priority

  action {
    type = "fixed-response"

    fixed_response {
      content_type = "application/json"
      message_body = jsonencode({ detail = "Bookings for this hotel have moved to the new Vayada booking system." })
      status_code  = "410"
    }
  }

  condition {
    host_header {
      values = ["pms-api.vayada.com"]
    }
  }

  condition {
    path_pattern {
      values = each.value.paths
    }
  }

  tags = {
    Name = "legacy-booking-block-${each.key}"
  }
}

resource "aws_lb_listener_rule" "legacy_booking_redirect" {
  for_each = local.legacy_booking_redirect_rules

  listener_arn = data.aws_lb_listener.https.arn
  priority     = each.value.priority

  action {
    type = "redirect"

    redirect {
      protocol    = "HTTPS"
      port        = "443"
      host        = each.value.to
      path        = "/#{path}"
      query       = "#{query}"
      status_code = "HTTP_302"
    }
  }

  condition {
    host_header {
      values = [each.key]
    }
  }

  tags = {
    Name = "legacy-booking-redirect-${each.value.priority}"
  }
}
