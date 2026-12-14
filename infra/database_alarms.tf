# VAY-2688: email a person before the production database runs short of
# connections, CPU or storage. Thresholds come from 30 Nov to 14 Dec 2026, when
# the peaks were 48 connections, 34% CPU over 5 minutes and 16.1 GiB free.
# docs/environments.md (Database alarms) has the steps to take, the rights an
# administrator must add first, and how the recipient is subscribed by hand:
# no address belongs in this public repository.

locals {
  database_alarm_dimensions = { DBInstanceIdentifier = "vayada-database" }
  database_alarm_steps      = "Steps: vayada-platform docs/environments.md, Database alarms."
}

# Not encrypted: CloudWatch can't publish through the AWS-managed SNS key, and
# the messages hold only alarm names and numbers.
resource "aws_sns_topic" "production_alarms" {
  name = "vayada-production-alarms"
}

resource "aws_cloudwatch_metric_alarm" "database_connections" {
  alarm_name        = "vayada-database-connections"
  alarm_description = "The production database has 120 or more connections; our apps can use 182. Above that, new requests fail. ${local.database_alarm_steps}"

  namespace   = "AWS/RDS"
  metric_name = "DatabaseConnections"
  dimensions  = local.database_alarm_dimensions
  statistic   = "Maximum"
  period      = 60

  # 2 of 3 minutes: the shortage in VAY-1308 was over after about 3 minutes.
  evaluation_periods  = 3
  datapoints_to_alarm = 2
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 120

  alarm_actions = [aws_sns_topic.production_alarms.arn]
  ok_actions    = [aws_sns_topic.production_alarms.arn]
}

resource "aws_cloudwatch_metric_alarm" "database_cpu" {
  alarm_name        = "vayada-database-cpu"
  alarm_description = "The production database's CPU has been at 80% or more for 15 minutes, so queries are slow. ${local.database_alarm_steps}"

  namespace   = "AWS/RDS"
  metric_name = "CPUUtilization"
  dimensions  = local.database_alarm_dimensions
  statistic   = "Average"
  period      = 300

  evaluation_periods  = 3
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 80

  alarm_actions = [aws_sns_topic.production_alarms.arn]
  ok_actions    = [aws_sns_topic.production_alarms.arn]
}

resource "aws_cloudwatch_metric_alarm" "database_free_storage" {
  alarm_name        = "vayada-database-free-storage"
  alarm_description = "The production database has less than 4 GiB of free storage. Something is filling it fast. ${local.database_alarm_steps}"

  namespace   = "AWS/RDS"
  metric_name = "FreeStorageSpace"
  dimensions  = local.database_alarm_dimensions
  statistic   = "Minimum"
  period      = 300

  # RDS adds storage by itself at 10% free (2 GiB of 20), so this comes first.
  # Once the disk has grown, raise this above 10% of the new size.
  evaluation_periods  = 2
  comparison_operator = "LessThanThreshold"
  threshold           = 4 * 1024 * 1024 * 1024

  alarm_actions = [aws_sns_topic.production_alarms.arn]
  ok_actions    = [aws_sns_topic.production_alarms.arn]
}
