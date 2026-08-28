output "bucket_name" {
  description = "S3 bucket that triggers the notification pipeline — upload a file here to test it."
  value       = aws_s3_bucket.uploads.id
}

output "sns_topic_arn" {
  description = "SNS topic ARN that publishes upload notifications and Lambda-error alarms."
  value       = aws_sns_topic.notifications.arn
}
