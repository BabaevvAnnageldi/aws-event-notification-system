"""
Triggered by S3 ObjectCreated events. For each uploaded file: writes a log
entry to DynamoDB, then publishes an email notification via SNS.

boto3 (the AWS SDK) is pre-bundled into every Python Lambda runtime, so no
external dependencies or pip install step are needed for this function.
"""
import datetime
import os
import uuid

import boto3

# Injected by Terraform's `environment` block on the aws_lambda_function
# resource — never hardcoded here, so this code has zero AWS-account- or
# resource-specific values baked into it.
TABLE_NAME = os.environ["TABLE_NAME"]
TOPIC_ARN = os.environ["TOPIC_ARN"]

dynamodb = boto3.resource("dynamodb")
table = dynamodb.Table(TABLE_NAME)
sns = boto3.client("sns")


def handler(event, context):
    for record in event["Records"]:
        bucket = record["s3"]["bucket"]["name"]
        file_name = record["s3"]["object"]["key"]
        event_id = str(uuid.uuid4())
        timestamp = datetime.datetime.utcnow().isoformat()

        table.put_item(
            Item={
                "event_id": event_id,
                "bucket": bucket,
                "file_name": file_name,
                "timestamp": timestamp,
            }
        )

        sns.publish(
            TopicArn=TOPIC_ARN,
            Subject="New file uploaded",
            Message=(
                f"File '{file_name}' was uploaded to bucket '{bucket}' "
                f"at {timestamp}.\nEvent ID: {event_id}"
            ),
        )

    return {"statusCode": 200}
