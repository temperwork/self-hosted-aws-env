# Your workers: the role and instance profile your EC2 workers run with.
# EC2 only: attach it to your instances with the instance profile below.

data "aws_iam_policy_document" "worker_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "worker" {
  name                 = "${var.name}-tw-worker"
  assume_role_policy   = data.aws_iam_policy_document.worker_trust.json
  max_session_duration = 43200
}

locals {
  # models, each s3://bucket/folder/ as {bucket, prefix}.
  models = [for u in values(var.models) : {
    bucket = split("/", trimprefix(u, "s3://"))[0]
    prefix = join("/", slice(split("/", trimprefix(u, "s3://")), 1, length(split("/", trimprefix(u, "s3://")))))
  }]
  # STUDIO_MODELS: repo=s3://..., comma-separated (download_models.py in the worker images).
  models_setting = join(",", [for repo, u in var.models : "${repo}=${u}"])
}

data "aws_iam_policy_document" "worker" {
  statement {
    sid       = "Queues"
    actions   = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility", "sqs:GetQueueAttributes"]
    resources = concat([for q in aws_sqs_queue.workers : q.arn], [aws_sqs_queue.judges.arn, aws_sqs_queue.api.arn])
  }
  # The judge worker puts the files of LLM steps on the judging queues (a
  # self-hosted judge model's), and that model's pods take them.
  dynamic "statement" {
    for_each = length(local.judging) > 0 ? [1] : []
    content {
      sid       = "JudgingQueues"
      actions   = ["sqs:SendMessage"]
      resources = [for q in local.judging : q.arn]
    }
  }
  # Judge workers' LLM steps, and Claude steps on the api queue, call the
  # bedrock_models in Bedrock, in this account (when the environment calls
  # Claude via your Bedrock): the Messages API, then InvokeModel on the model
  # or a US or global inference profile (which may serve it from another region).
  dynamic "statement" {
    for_each = length(var.bedrock_models) > 0 ? [1] : []
    content {
      sid     = "LlmJudges"
      actions = ["bedrock:InvokeModel"]
      resources = flatten([for m in var.bedrock_models : [
        "arn:${local.partition}:bedrock:*::foundation-model/${m}",
        "arn:${local.partition}:bedrock:::foundation-model/${m}", # what a global inference profile calls
        "arn:${local.partition}:bedrock:*:*:inference-profile/*${m}",
      ]])
    }
  }
  dynamic "statement" {
    for_each = length(var.bedrock_models) > 0 ? [1] : []
    content {
      sid       = "LlmJudgesMessages"
      actions   = ["bedrock-mantle:CreateInference"]
      resources = ["*"]
    }
  }
  statement {
    sid       = "Objects"
    actions   = ["s3:GetObject", "s3:PutObject"]
    resources = ["${local.bucket_arn}/*", "${local.control_arn}/*"]
  }
  statement {
    sid       = "List"
    actions   = ["s3:ListBucket"]
    resources = [local.bucket_arn, local.control_arn]
  }
  # The models your pods copy instead of downloading them (models).
  dynamic "statement" {
    for_each = length(local.models) > 0 ? [1] : []
    content {
      sid       = "Models"
      actions   = ["s3:GetObject"]
      resources = [for m in local.models : "arn:${local.partition}:s3:::${m.bucket}/${m.prefix}*"]
    }
  }
  dynamic "statement" {
    for_each = length(local.models) > 0 ? [1] : []
    content {
      sid       = "ModelsList"
      actions   = ["s3:ListBucket"]
      resources = distinct([for m in local.models : "arn:${local.partition}:s3:::${m.bucket}"])
    }
  }
  dynamic "statement" {
    for_each = var.enroll_token_parameter != "" ? [1] : []
    content {
      sid       = "EnrollToken"
      actions   = ["ssm:GetParameter"]
      resources = ["arn:${local.partition}:ssm:${local.region}:${data.aws_caller_identity.current.account_id}:parameter${var.enroll_token_parameter}"]
    }
  }
  dynamic "statement" { # your own judge images' environment variables
    for_each = var.judge_worker.docker_env_parameter != "" ? [1] : []
    content {
      sid       = "JudgeImageEnv"
      actions   = ["ssm:GetParameter"]
      resources = ["arn:${local.partition}:ssm:${local.region}:${data.aws_caller_identity.current.account_id}:parameter${var.judge_worker.docker_env_parameter}"]
    }
  }
}

resource "aws_iam_role_policy" "worker" {
  name   = "tw-worker"
  role   = aws_iam_role.worker.id
  policy = data.aws_iam_policy_document.worker.json
}

resource "aws_iam_instance_profile" "worker" {
  name = "${var.name}-tw-worker"
  role = aws_iam_role.worker.name
}
