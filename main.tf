terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

# Needed to build a precise ARN for the Lambda's own CloudWatch log group,
# so the IAM policy can name that exact resource instead of using "*".
data "aws_caller_identity" "current" {}

locals {
  function_name = "event-notification-handler"
}


# =============================================================================
# S3 — the bucket that triggers the whole pipeline on upload
# =============================================================================

# S3 bucket names are unique across ALL of AWS, not just this account — a
# random suffix guarantees this won't collide with someone else's bucket.
resource "random_id" "suffix" {
  byte_length = 3
}

resource "aws_s3_bucket" "uploads" {
  bucket = "event-notification-uploads-${random_id.suffix.hex}"
}


# =============================================================================
# DYNAMODB — the event log
# =============================================================================

resource "aws_dynamodb_table" "notification_log" {
  name         = "notification-log-tf"
  billing_mode = "PAY_PER_REQUEST" # no capacity to provision ahead of time — scales to zero and to spikes automatically
  hash_key     = "event_id"

  attribute {
    name = "event_id"
    type = "S" # "S" = String. DynamoDB only needs the KEY attribute's type up front.
  }
}


# =============================================================================
# SNS — the email notification
# =============================================================================

resource "aws_sns_topic" "notifications" {
  name = "event-notification-topic"

  # Encrypts messages at rest using AWS's own managed key for SNS — no KMS
  # key to create, pay for, or rotate yourself.
  kms_master_key_id = "alias/aws/sns"
}

resource "aws_sns_topic_subscription" "email" {
  topic_arn = aws_sns_topic.notifications.arn
  protocol  = "email"
  endpoint  = var.notification_email
}


# =============================================================================
# LAMBDA — reacts to the upload, writes the log entry, publishes to SNS
# =============================================================================

# Terraform zips lambda_function.py for you on every apply — no manual
# `zip` command, no build step.
data "archive_file" "lambda" {
  type        = "zip"
  source_file = "${path.module}/lambda_function.py"
  output_path = "${path.module}/lambda_function.zip"
}

resource "aws_iam_role" "lambda_exec" {
  name = "event-notification-lambda-exec"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "lambda.amazonaws.com" }
    }]
  })
}

# A single inline policy, scoped to exactly the five actions on exactly the
# three resources this function needs — no AWS-managed "FullAccess"
# policies anywhere in this project.
#
# Note: the CloudWatch Logs resource ARN below uses local.function_name
# (a plain string) rather than aws_lambda_function.notifier.function_name.
# Referencing the Lambda resource here would create a circular dependency —
# this IAM role must exist BEFORE the Lambda function can be created, so
# the policy can't simultaneously depend on that same Lambda's attributes.
resource "aws_iam_role_policy" "lambda_permissions" {
  name = "event-notification-lambda-permissions"
  role = aws_iam_role.lambda_exec.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "PublishToTopic"
        Effect   = "Allow"
        Action   = "sns:Publish"
        Resource = aws_sns_topic.notifications.arn
      },
      {
        Sid      = "WriteToLogTable"
        Effect   = "Allow"
        Action   = "dynamodb:PutItem"
        Resource = aws_dynamodb_table.notification_log.arn
      },
      {
        Sid    = "WriteOwnLogs"
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents",
        ]
        Resource = "arn:aws:logs:${var.aws_region}:${data.aws_caller_identity.current.account_id}:log-group:/aws/lambda/${local.function_name}:*"
      }
    ]
  })
}

resource "aws_lambda_function" "notifier" {
  function_name    = local.function_name
  role             = aws_iam_role.lambda_exec.arn
  handler          = "lambda_function.handler" # filename.function_name
  runtime          = "python3.12"
  filename         = data.archive_file.lambda.output_path
  source_code_hash = data.archive_file.lambda.output_base64sha256 # redeploys the function whenever the zipped code actually changes
  timeout          = 10

  environment {
    variables = {
      TABLE_NAME = aws_dynamodb_table.notification_log.name
      TOPIC_ARN  = aws_sns_topic.notifications.arn
    }
  }
}


# =============================================================================
# THE TRIGGER — S3 "on upload, invoke Lambda" wiring
# =============================================================================

# S3 needs explicit permission to invoke this Lambda — without this, S3
# silently fails to trigger anything, with no obvious error anywhere.
resource "aws_lambda_permission" "allow_s3" {
  statement_id  = "AllowS3Invoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.notifier.function_name
  principal     = "s3.amazonaws.com"
  source_arn    = aws_s3_bucket.uploads.arn
}

resource "aws_s3_bucket_notification" "on_upload" {
  bucket = aws_s3_bucket.uploads.id

  lambda_function {
    lambda_function_arn = aws_lambda_function.notifier.arn
    events              = ["s3:ObjectCreated:*"] # covers PUT, POST, and multipart-upload completions
  }

  # Must wait for the permission above to exist before S3 will accept this
  # notification config — otherwise apply can fail or silently misconfigure.
  depends_on = [aws_lambda_permission.allow_s3]
}


# =============================================================================
# MONITORING — alert on Lambda failures
# =============================================================================

resource "aws_cloudwatch_metric_alarm" "lambda_errors" {
  alarm_name          = "event-notification-lambda-errors"
  alarm_description   = "Fires if the notifier Lambda throws any error."
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 1
  metric_name         = "Errors"
  namespace           = "AWS/Lambda"
  period              = 300
  statistic           = "Sum"
  threshold           = 0
  treat_missing_data  = "notBreaching" # no invocations yet isn't the same as an error

  dimensions = {
    FunctionName = aws_lambda_function.notifier.function_name
  }

  alarm_actions = [aws_sns_topic.notifications.arn]
}
