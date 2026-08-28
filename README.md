# Event-Driven Notification System

An S3 upload automatically produces a durable log entry and an email
alert — entirely through managed AWS services, wired together with
Terraform, with no server running in between to poll or wait.

## Architecture

```
  File uploaded
     |
     v
  S3 bucket
     |
     |  S3 fires an event: "a new object was created"
     v
  Lambda (event-notification-handler)
     |
     ├──writes──►  DynamoDB (notification-log-tf)
     |
     └──publishes──►  SNS topic  ──emails──►  you

  CloudWatch watches the Lambda's "Errors" metric and alerts via the
  same SNS topic if the function ever fails.
```

**Flow:** a file lands in the S3 bucket → S3 itself invokes the Lambda
function directly (no polling) → Lambda writes one row to DynamoDB
(`event_id`, bucket, file name, timestamp) and publishes a message to SNS
→ SNS emails the confirmed subscriber. Separately, a CloudWatch alarm
watches the Lambda's own error count and — if it's ever greater than
zero — publishes to the same SNS topic, so failures get surfaced the same
way successes do.

## Dashboard

A CloudWatch dashboard tracking the Lambda's invocation count and error
count — the visible confirmation that the pipeline runs cleanly (one
invocation, zero errors, from the test upload below):

![CloudWatch dashboard showing Lambda invocations and errors](screenshots/cloudwatch-dashboard.png)

## Services used, and why

| Service | Role |
|---|---|
| **S3** | The trigger source — any uploaded file starts the pipeline. |
| **Lambda** | The logic: reads the S3 event, writes to DynamoDB, publishes to SNS. Runs only when triggered — no idle cost. |
| **DynamoDB** | A durable, queryable log of every event, keyed by a generated `event_id`. `PAY_PER_REQUEST` billing — no capacity to provision ahead of time. |
| **SNS** | Decouples "something happened" from "how you're told" — Lambda just publishes a message; SNS handles fanning it out by email. Also reused as the CloudWatch alarm's notification target. |
| **IAM** | A single inline policy on the Lambda's execution role, scoped to exactly the actions this function needs on exactly the resources it needs — no broader managed policies. |
| **CloudWatch** | Automatic Lambda logs, plus an explicit metric alarm on the `Errors` metric so failures are actively surfaced, not just sitting in a log nobody reads. |

## Security highlights

- **Least-privilege IAM.** The Lambda's inline policy grants exactly:
  `sns:Publish` on this one topic ARN, `dynamodb:PutItem` on this one table
  ARN, and the three CloudWatch Logs actions scoped to this one function's
  log group ARN. No `dynamodb:*`, no `sns:*`, no AWS-managed `FullAccess`
  policy anywhere in this project.
- **Encryption at rest.** The SNS topic uses `kms_master_key_id =
  "alias/aws/sns"` — AWS's own managed key, so messages are encrypted at
  rest with no key management overhead.
- **No hardcoded secrets/ARNs in code.** `lambda_function.py` reads
  `TABLE_NAME` and `TOPIC_ARN` from environment variables that Terraform
  injects — the same code would work unchanged in a different AWS account
  or region.
- **CloudWatch error alarm.** Failures don't fail silently — a Lambda error
  triggers the same SNS topic used for normal notifications.

## Files in this project

| File | Purpose |
|---|---|
| `main.tf` | Every AWS resource: S3 bucket, DynamoDB table, SNS topic + subscription, IAM role + inline policy, Lambda function, the S3→Lambda trigger, and the CloudWatch alarm. |
| `variables.tf` | Inputs: `aws_region` (defaults to `us-east-1`) and `notification_email` (required, no default — you must supply it). |
| `outputs.tf` | Prints the bucket name and SNS topic ARN after `apply`. |
| `lambda_function.py` | The actual handler logic. Reads config from environment variables only — nothing account-specific is hardcoded. |
| `.gitignore` | Keeps Terraform state, the `.terraform/` cache, the zipped Lambda package, and the provider lock file out of version control. |

## How to deploy

```bash
terraform init
terraform plan -var="notification_email=your@email.com"
terraform apply -var="notification_email=your@email.com"
```

`init` downloads the provider plugins. `plan` is a dry run — review it
before applying anything. `apply` is the only step that creates real,
billable AWS resources.

**Right after `apply`,** check your inbox — SNS sends a **subscription
confirmation link** to `notification_email`. Click it once. Until you do,
the pipeline still runs successfully (files still get logged to DynamoDB),
but no email will ever arrive — SNS silently drops notifications to
unconfirmed addresses.

## Testing it

```bash
echo "hello" > test.txt
aws s3 cp test.txt "s3://$(terraform output -raw bucket_name)/"
aws dynamodb scan --table-name notification-log-tf
```

You should see one new item in the scan output, and (once confirmed) an
email notification.

## How to clean up

```bash
terraform destroy -var="notification_email=your@email.com"
```

Removes every resource this project created.

## What I learned

- How to wire an S3 event directly to a Lambda function without any
  polling — `aws_s3_bucket_notification` + `aws_lambda_permission` is the
  minimal pair needed, and forgetting the permission resource is a common
  silent-failure trap.
- Why an IAM policy for a Lambda's own CloudWatch Logs access can't
  reference that same Lambda resource's computed attributes — it creates a
  circular dependency, since the role must exist before the function does.
  Using a `local` value for the shared name instead resolves it.
- That "least privilege" is a concrete, checkable thing: every action in
  the IAM policy maps to exactly one resource ARN, not a wildcard.
- How `archive_file` + `source_code_hash` lets Terraform automatically
  redeploy Lambda code only when it actually changes, without a separate
  build/zip step to remember.
