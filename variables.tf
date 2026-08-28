variable "aws_region" {
  description = "AWS region for all resources."
  type        = string
  default     = "us-east-1"
}

variable "notification_email" {
  description = <<-EOT
    Email address to subscribe to the SNS topic.
    AWS emails this address a confirmation link right after `apply` —
    notifications won't actually deliver until you click it once.
  EOT
  type        = string
}
