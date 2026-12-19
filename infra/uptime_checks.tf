# VAY-2717: email a person when a Vayada site or the API stops answering, and
# again when it is back. Route 53 checks each address over HTTPS every 30
# seconds from several regions. docs/environments.md (Uptime checks) has the
# steps to take, the rights an administrator must add first, and how the
# recipient is subscribed by hand: no address belongs in this public repository.
#
# Route 53 reports health check numbers only in us-east-1, and an alarm can
# only send to a topic in its own region, so the alarms and their topic live
# there. About $7 a month (four HTTPS checks on the load balancer, one on
# Cloudflare); at most about $14 if AWS bills the load balancer as non-AWS.

locals {
  uptime_checks = {
    landing       = { host = "vayada.com", path = "/", what = "The landing page vayada.com" }
    api           = { host = "next-api.vayada.com", path = "/health", what = "The API (next-api)" }
    pms           = { host = "next-pms.vayada.com", path = "/", what = "The PMS" }
    sign-in       = { host = "next-booking-admin.vayada.com", path = "/login", what = "The sign-in page" }
    booking-pages = { host = "next-booking.vayada.com", path = "/api/health", what = "The booking pages' host (its own health route, so the probe does no hotel lookup)" }
  }
  uptime_steps = "Steps: vayada-platform docs/environments.md, Uptime checks."
}

resource "aws_route53_health_check" "uptime" {
  for_each = local.uptime_checks

  type              = "HTTPS"
  fqdn              = each.value.host
  port              = 443
  resource_path     = each.value.path
  enable_sni        = true
  request_interval  = 30
  failure_threshold = 3

  tags = { Name = "vayada-uptime-${each.key}" }
}

# Not encrypted: CloudWatch can't publish through the AWS-managed SNS key, and
# the messages hold only alarm names and numbers.
resource "aws_sns_topic" "production_alarms_us_east_1" {
  provider = aws.us_east_1
  name     = "vayada-production-alarms"
}

resource "aws_cloudwatch_metric_alarm" "uptime" {
  for_each = local.uptime_checks
  provider = aws.us_east_1

  alarm_name        = "vayada-uptime-${each.key}"
  alarm_description = "${each.value.what} (https://${each.value.host}${each.value.path}) doesn't answer for nearly all Route 53 checkers. ${local.uptime_steps}"

  namespace   = "AWS/Route53"
  metric_name = "HealthCheckStatus"
  dimensions  = { HealthCheckId = aws_route53_health_check.uptime[each.key].id }
  statistic   = "Minimum"
  period      = 60

  # 2 bad minutes: a single slow answer or one rollout step doesn't email.
  evaluation_periods  = 2
  comparison_operator = "LessThanThreshold"
  threshold           = 1

  alarm_actions = [aws_sns_topic.production_alarms_us_east_1.arn]
  ok_actions    = [aws_sns_topic.production_alarms_us_east_1.arn]
}
