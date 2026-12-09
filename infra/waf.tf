# VAY-2629: rate limits for mcp.vayada.com in front of next-api, as AWS WAF on the backend load
# balancer (mcp.vayada.com is DNS-only, so Cloudflare can't limit it). An AI app that ignores
# next-api's own limits (120 requests a minute per AI app) and loops is refused here, before its
# requests cost next-api CPU (VAY-2510 load test, scenario S2).
#
# Two rate-based rules, both only for requests to mcp.vayada.com:
#   1. per token (the Authorization header) on /mcp: one looping AI app is cut without touching
#      other hotels on the same AI app, which call from the same shared addresses;
#   2. per address, as a backstop for requests with no token or a new made-up token each time.
#      Set high, so Claude's and ChatGPT's shared addresses carry many hotels at full speed.
# Every other host and path passes through untouched (default action: allow).
#
# Rollout: "count" first. A rule then only counts what it would refuse (CloudWatch: AWS/WAFV2,
# WebACL vayada-backend-alb, metric CountedRequests per rule). After a week with normal use
# counting nothing, switch mode to "block": the rules then answer 429 {"error":"rate_limited"},
# the same body next-api sends.
#
# Sampled requests stay off: WAF would keep each sampled request's headers for three hours,
# including the Authorization tokens of AI apps and of signed-in staff on every host.
variable "mcp_rate_limit" {
  type = object({
    mode                   = string
    per_token_per_minute   = number
    per_address_per_minute = number
  })
  default = {
    mode                   = "count"
    per_token_per_minute   = 300
    per_address_per_minute = 6000
  }
  description = "VAY-2629 WAF rate limits for mcp.vayada.com: mode (count or block) and the limits per minute."

  validation {
    condition = (
      contains(["count", "block"], var.mcp_rate_limit.mode) &&
      var.mcp_rate_limit.per_token_per_minute >= 120 &&
      var.mcp_rate_limit.per_address_per_minute >= var.mcp_rate_limit.per_token_per_minute
    )
    error_message = "mcp_rate_limit.mode must be count or block; the per-token limit must allow next-api's own 120 a minute, and the per-address limit must be at least the per-token one."
  }
}

locals {
  # AWS WAF rejects strings outside these patterns only at apply time (CreateWebACL 400), so the web
  # ACL's precondition checks them in every plan. The apply of #794 failed on a ";" in the description.
  waf_name        = "vayada-backend-alb"
  waf_description = "VAY-2629 rate limits for mcp.vayada.com, everything else passes"
  waf_patterns = {
    name        = "^[\\w\\-]{1,128}$"
    description = "^[\\w+=:#@/\\-,\\.][\\w+=:#@/\\-,\\.\\s]+[\\w+=:#@/\\-,\\.]$"
    metric_name = "^[\\w#:\\.\\-/]{1,255}$"
  }

  # Both rules only look at requests to mcp.vayada.com. Starts-with, lowercased, so a port or a
  # different case in the Host header can't slip past.
  mcp_host_match = {
    field                 = "host"
    positional_constraint = "STARTS_WITH"
    search_string         = "mcp.vayada.com"
  }
  mcp_rate_rules = {
    mcp-per-token = {
      priority = 10
      limit    = var.mcp_rate_limit.per_token_per_minute
      key      = "token"
    }
    mcp-per-address = {
      priority = 20
      limit    = var.mcp_rate_limit.per_address_per_minute
      key      = "address"
    }
  }
}

resource "aws_wafv2_web_acl" "backend_alb" {
  name        = local.waf_name
  description = local.waf_description
  scope       = "REGIONAL"

  lifecycle {
    precondition {
      condition = (
        can(regex(local.waf_patterns.name, local.waf_name)) &&
        length(local.waf_description) <= 256 && can(regex(local.waf_patterns.description, local.waf_description)) &&
        alltrue([for name in keys(local.mcp_rate_rules) : can(regex(local.waf_patterns.name, name)) && can(regex(local.waf_patterns.metric_name, name))]) &&
        can(regex(local.waf_patterns.metric_name, local.waf_name)) &&
        can(regex(local.waf_patterns.name, "rate_limited"))
      )
      error_message = "A WAF name, description, rule name, metric name or response body key doesn't match AWS WAF's pattern; CreateWebACL would fail with 400 at apply."
    }
  }

  default_action {
    allow {}
  }

  custom_response_body {
    key          = "rate_limited"
    content      = jsonencode({ error = "rate_limited" })
    content_type = "APPLICATION_JSON"
  }

  dynamic "rule" {
    for_each = local.mcp_rate_rules
    content {
      name     = rule.key
      priority = rule.value.priority

      action {
        dynamic "count" {
          for_each = var.mcp_rate_limit.mode == "count" ? [1] : []
          content {}
        }
        dynamic "block" {
          for_each = var.mcp_rate_limit.mode == "block" ? [1] : []
          content {
            custom_response {
              response_code            = 429
              custom_response_body_key = "rate_limited"
              response_header {
                name  = "retry-after"
                value = "60"
              }
            }
          }
        }
      }

      statement {
        rate_based_statement {
          limit                 = rule.value.limit
          evaluation_window_sec = 60
          aggregate_key_type    = rule.value.key == "token" ? "CUSTOM_KEYS" : "IP"

          # Per token: requests without an Authorization header aren't counted by this rule
          # (rule 2 counts them by address).
          dynamic "custom_key" {
            for_each = rule.value.key == "token" ? [1] : []
            content {
              header {
                name = "authorization"
                text_transformation {
                  priority = 0
                  type     = "NONE"
                }
              }
            }
          }

          scope_down_statement {
            dynamic "byte_match_statement" {
              # Per address: every path on mcp.vayada.com.
              for_each = rule.value.key == "address" ? [1] : []
              content {
                positional_constraint = local.mcp_host_match.positional_constraint
                search_string         = local.mcp_host_match.search_string
                field_to_match {
                  single_header {
                    name = local.mcp_host_match.field
                  }
                }
                text_transformation {
                  priority = 0
                  type     = "LOWERCASE"
                }
              }
            }

            dynamic "and_statement" {
              # Per token: /mcp on mcp.vayada.com.
              for_each = rule.value.key == "token" ? [1] : []
              content {
                statement {
                  byte_match_statement {
                    positional_constraint = local.mcp_host_match.positional_constraint
                    search_string         = local.mcp_host_match.search_string
                    field_to_match {
                      single_header {
                        name = local.mcp_host_match.field
                      }
                    }
                    text_transformation {
                      priority = 0
                      type     = "LOWERCASE"
                    }
                  }
                }
                statement {
                  byte_match_statement {
                    positional_constraint = "STARTS_WITH"
                    search_string         = "/mcp"
                    field_to_match {
                      uri_path {}
                    }
                    text_transformation {
                      priority = 0
                      type     = "NONE"
                    }
                  }
                }
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = rule.key
        sampled_requests_enabled   = false
      }
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = local.waf_name
    sampled_requests_enabled   = false
  }
}

resource "aws_wafv2_web_acl_association" "backend_alb" {
  resource_arn = data.aws_lb.main.arn
  web_acl_arn  = aws_wafv2_web_acl.backend_alb.arn
}
