# Weekly Channex staging rehearsal of the Booking.com self-connect (VAY-2712).
# A small Lambda (channex_staging_rehearsal/handler.py) runs every Monday at 08:00 UTC
# against staging.channex.io only: it connects a Channex test hotel to the sandbox
# property, maps, switches on with no sales, opens, and always ends with no sales
# again. It replaces the laptop's daily rehearse-daily.sh, which skipped every day
# the laptop slept. docs/environments.md (Channex staging rehearsal) has the steps,
# what to do when it fails, and the rights an administrator must add first.
#
# The staging key stays in SSM (/vayada/staging/next-channex-test-api-key, set by
# hand, see docs/channex-staging-restrictions.md): only its ARN is here, and the
# function reads it when it runs. A failed run emails through the database alarms'
# topic. Cost: about $0.20 a month (one 1-2 minute run a week, two alarms at $0.10).

locals {
  rehearsal_name          = "vayada-channex-staging-rehearsal"
  rehearsal_key_parameter = "/vayada/staging/next-channex-test-api-key"
  rehearsal_steps         = "Steps: vayada-platform docs/environments.md, Channex staging rehearsal."
}

data "archive_file" "channex_staging_rehearsal" {
  type        = "zip"
  source_file = "${path.module}/channex_staging_rehearsal/handler.py"
  output_path = "${path.module}/.build/channex_staging_rehearsal.zip"
  # The same zip, and code hash, whatever the checkout's file modes.
  output_file_mode = "0644"
}

resource "aws_iam_role" "channex_staging_rehearsal" {
  name        = local.rehearsal_name
  description = "VAY-2712: the weekly Channex staging rehearsal Lambda. Reads only the staging Channex key."

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "channex_staging_rehearsal" {
  name = "channex-staging-rehearsal"
  role = aws_iam_role.channex_staging_rehearsal.id

  # The key is a SecureString under the AWS-managed key aws/ssm: SSM decrypts it for
  # any account principal allowed to read the parameter, so no KMS grant is needed.
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ReadTheStagingChannexKey"
        Effect   = "Allow"
        Action   = "ssm:GetParameter"
        Resource = "arn:aws:ssm:${var.aws_region}:${var.aws_account_id}:parameter${local.rehearsal_key_parameter}"
      },
      {
        Sid      = "WriteItsOwnLog"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.channex_staging_rehearsal.arn}:*"
      },
    ]
  })
}

resource "aws_cloudwatch_log_group" "channex_staging_rehearsal" {
  name              = "/aws/lambda/${local.rehearsal_name}"
  retention_in_days = 90
}

resource "aws_lambda_function" "channex_staging_rehearsal" {
  function_name = local.rehearsal_name
  description   = "VAY-2712: weekly Booking.com self-connect rehearsal on Channex staging (writes to staging only)."
  role          = aws_iam_role.channex_staging_rehearsal.arn

  filename         = data.archive_file.channex_staging_rehearsal.output_path
  source_code_hash = data.archive_file.channex_staging_rehearsal.output_base64sha256
  handler          = "handler.handler"
  runtime          = "python3.12"
  architectures    = ["arm64"]
  memory_size      = 128
  # A whole run takes 1-2 minutes. The handler stops rehearsing with 7 minutes left and keeps them for the pause.
  timeout = 900

  environment {
    variables = { CHANNEX_KEY_PARAMETER = local.rehearsal_key_parameter }
  }

  depends_on = [aws_cloudwatch_log_group.channex_staging_rehearsal, aws_iam_role_policy.channex_staging_rehearsal]
}

# A failed run is never repeated by itself: every run connects a new channel.
resource "aws_lambda_function_event_invoke_config" "channex_staging_rehearsal" {
  function_name                = aws_lambda_function.channex_staging_rehearsal.function_name
  maximum_retry_attempts       = 0
  maximum_event_age_in_seconds = 3600
}

resource "aws_cloudwatch_event_rule" "channex_staging_rehearsal" {
  name                = local.rehearsal_name
  description         = "VAY-2712: the Channex staging rehearsal, every Monday at 08:00 UTC."
  schedule_expression = "cron(0 8 ? * MON *)"
}

resource "aws_cloudwatch_event_target" "channex_staging_rehearsal" {
  rule = aws_cloudwatch_event_rule.channex_staging_rehearsal.name
  arn  = aws_lambda_function.channex_staging_rehearsal.arn
}

resource "aws_lambda_permission" "channex_staging_rehearsal" {
  statement_id  = "WeeklySchedule"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.channex_staging_rehearsal.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.channex_staging_rehearsal.arn
}

# Named under the error alarms' prefix, so the error alarms' rights cover it.
resource "aws_cloudwatch_metric_alarm" "channex_staging_rehearsal" {
  alarm_name        = "vayada-errors-channex-staging-rehearsal"
  alarm_description = "The weekly Channex staging rehearsal failed (a step, a refused call, or a pause it couldn't confirm). Read /aws/lambda/${local.rehearsal_name}. ${local.rehearsal_steps}"

  namespace   = "AWS/Lambda"
  metric_name = "Errors"
  dimensions  = { FunctionName = aws_lambda_function.channex_staging_rehearsal.function_name }
  statistic   = "Sum"
  period      = 3600

  evaluation_periods  = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1
  # No data between the weekly runs.
  treat_missing_data = "notBreaching"

  alarm_actions = [aws_sns_topic.production_alarms.arn]
  ok_actions    = [aws_sns_topic.production_alarms.arn]
}

# The schedule, its permission or the function itself can break without a failed run: then nothing runs at all.
# One run a week, so 7 days without one emails. After the first apply it fires until the first run: start one by
# hand (docs/environments.md).
resource "aws_cloudwatch_metric_alarm" "channex_staging_rehearsal_not_run" {
  alarm_name        = "vayada-errors-channex-staging-rehearsal-not-run"
  alarm_description = "The weekly Channex staging rehearsal hasn't run for 7 days. Check the rule ${local.rehearsal_name} and the function. ${local.rehearsal_steps}"

  namespace   = "AWS/Lambda"
  metric_name = "Invocations"
  dimensions  = { FunctionName = aws_lambda_function.channex_staging_rehearsal.function_name }
  statistic   = "Sum"
  period      = 86400

  evaluation_periods  = 7
  datapoints_to_alarm = 7
  comparison_operator = "LessThanThreshold"
  threshold           = 1
  treat_missing_data  = "breaching"

  alarm_actions = [aws_sns_topic.production_alarms.arn]
  ok_actions    = [aws_sns_topic.production_alarms.arn]
}
