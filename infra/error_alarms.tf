# VAY-2719: email a person when the production apps suddenly log many errors.
# Log metric filters count error lines in the apps' log groups; an alarm on
# each count emails through the database alarms' topic (database_alarms.tf)
# when it fires and again when it clears. Spikes only: a single new kind of
# error doesn't email. docs/environments.md (Error alarms) has the steps to
# take and the rights an administrator must add first.
#
# Thresholds come from 15 to 18 Dec 2026: next-api logged 1 error and no 5xx
# answer in 3 days; the web apps logged one burst of 12 errors in 15 seconds.
# About $1.20 a month at most (3 custom metrics, 3 alarms). The first apply
# sends one "OK" email per alarm: they start without data and turn OK.

locals {
  error_alarm_namespace = "Vayada/Errors"
  error_alarm_steps     = "Steps: vayada-platform docs/environments.md, Error alarms."

  # Next.js prints each server error with a leading "⨯".
  web_error_log_groups = [
    "/ecs/vayada-next-booking-frontend",
    "/ecs/vayada-next-pms-frontend",
    "/ecs/vayada-next-booking-admin",
    "/ecs/vayada-next-marketplace-admin",
  ]
}

resource "aws_cloudwatch_log_metric_filter" "api_errors" {
  name           = "vayada-errors-api"
  log_group_name = aws_cloudwatch_log_group.ecs["/ecs/vayada-next-api"].name
  # pino levels: 50 error, 60 fatal.
  pattern = "{ $.level >= 50 }"

  metric_transformation {
    name      = "ApiErrors"
    namespace = local.error_alarm_namespace
    value     = "1"
  }
}

resource "aws_cloudwatch_log_metric_filter" "api_5xx" {
  name           = "vayada-errors-api-5xx"
  log_group_name = aws_cloudwatch_log_group.ecs["/ecs/vayada-next-api"].name
  # Only the access line: Fastify's error handler logs the same status once more for an unhandled 500.
  pattern = "{ $.res.statusCode >= 500 && $.msg = \"request completed\" }"

  metric_transformation {
    name      = "Api5xx"
    namespace = local.error_alarm_namespace
    value     = "1"
  }
}

# One metric for all web apps: each filter adds to the same count.
resource "aws_cloudwatch_log_metric_filter" "web_errors" {
  for_each = toset(local.web_error_log_groups)

  name           = "vayada-errors-web"
  log_group_name = aws_cloudwatch_log_group.ecs[each.value].name
  pattern        = "\"⨯\""

  metric_transformation {
    name      = "WebErrors"
    namespace = local.error_alarm_namespace
    value     = "1"
  }
}

resource "aws_cloudwatch_metric_alarm" "api_errors" {
  alarm_name        = "vayada-errors-api"
  alarm_description = "next-api logged 5 or more errors in 5 minutes (usually about 1 in 3 days). Read /ecs/vayada-next-api for level 50. ${local.error_alarm_steps}"

  namespace   = local.error_alarm_namespace
  metric_name = aws_cloudwatch_log_metric_filter.api_errors.metric_transformation[0].name
  statistic   = "Sum"
  period      = 300

  evaluation_periods  = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 5
  # The filters write nothing while there is no error.
  treat_missing_data = "notBreaching"

  alarm_actions = [aws_sns_topic.production_alarms.arn]
  ok_actions    = [aws_sns_topic.production_alarms.arn]
}

resource "aws_cloudwatch_metric_alarm" "api_5xx" {
  alarm_name        = "vayada-errors-api-5xx"
  alarm_description = "next-api answered 5 or more requests with a 5xx in 5 minutes (usually none). Read /ecs/vayada-next-api for res.statusCode >= 500. ${local.error_alarm_steps}"

  namespace   = local.error_alarm_namespace
  metric_name = aws_cloudwatch_log_metric_filter.api_5xx.metric_transformation[0].name
  statistic   = "Sum"
  period      = 300

  evaluation_periods  = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 5
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.production_alarms.arn]
  ok_actions    = [aws_sns_topic.production_alarms.arn]
}

resource "aws_cloudwatch_metric_alarm" "web_errors" {
  alarm_name        = "vayada-errors-web"
  alarm_description = "The booking pages, PMS, sign-in and admin apps logged 20 or more errors in 10 minutes (the largest burst seen was 12). ${local.error_alarm_steps}"

  namespace   = local.error_alarm_namespace
  metric_name = "WebErrors"
  statistic   = "Sum"
  period      = 600

  evaluation_periods  = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 20
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.production_alarms.arn]
  ok_actions    = [aws_sns_topic.production_alarms.arn]

  depends_on = [aws_cloudwatch_log_metric_filter.web_errors]
}
