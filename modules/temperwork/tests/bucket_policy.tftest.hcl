# temperwork's access, offline: `terraform test` in modules/temperwork (no
# AWS account: a mocked provider, nothing real is made). Checked: the
# temperwork's role writes only the control bucket, never the data bucket, and
# is denied reading the data except through your VPC endpoints (or, with
# test_mode, from the test ranges or anywhere). The mock doesn't
# render the JSON, so the statements are checked as the module writes them.

mock_provider "aws" {
  mock_data "aws_iam_policy_document" { # the resources want a JSON object; the statements are what's checked
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  mock_data "aws_region" {
    defaults = { region = "us-west-2" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "222222222222" }
  }
  mock_data "aws_ssm_parameter" {
    defaults = { value = "ami-0123456789abcdef0" }
  }
  mock_data "aws_subnet" {
    defaults = { vpc_id = "vpc-0123456789abcdef0" }
  }
  mock_resource "aws_launch_template" {
    defaults = { id = "lt-0123456789abcdef0" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::222222222222:role/temperwork-cp-acme" }
  }
  mock_resource "aws_s3_bucket" {
    defaults = { bucket = "acme-control" }
  }
}

variables {
  name                = "acme"
  bucket              = "acme-data" # a bucket of theirs: its name is known at plan time
  temperwork_role_arn = "arn:aws:iam::111111111111:role/temperwork-task"
  external_id         = "0123456789abcdef0123"
}

run "vpce" {
  command = apply
  variables {
    vpc_endpoint_id  = "vpce-gateway"
    vpc_endpoint_ids = ["vpce-interface"]
  }
  assert {
    condition = one([for st in data.aws_iam_policy_document.bucket.statement : st
      if st.sid == "TemperworkReadsOnlyFromYourNetwork"]).effect == "Deny" && anytrue([
      for c in one([for st in data.aws_iam_policy_document.bucket.statement : st if st.sid == "TemperworkReadsOnlyFromYourNetwork"]).condition :
      c.test == "StringNotEquals" && c.variable == "aws:SourceVpce" && toset(c.values) == toset(["vpce-gateway", "vpce-interface"])
    ])
    error_message = "vpce: temperwork's role is denied the data unless the request comes through one of your endpoints"
  }
  assert {
    condition = alltrue([for st in data.aws_iam_policy_document.bucket.statement :
    one(st.principals).identifiers == toset(["arn:aws:iam::222222222222:role/temperwork-cp-acme"])])
    error_message = "the data bucket's statements name only temperwork's role"
  }
  assert {
    condition     = tolist(aws_s3_bucket_cors_configuration.data.cors_rule)[0].allowed_origins == toset(["https://temperwork.com"])
    error_message = "CORS lets temperwork's page in by default"
  }
}

run "test_mode_ip" {
  command = apply
  variables {
    test_mode = { access = "ip", cidrs = ["203.0.113.0/24", "198.51.100.7/32"] }
  }
  assert {
    condition = anytrue([
      for c in one([for st in data.aws_iam_policy_document.bucket.statement : st if st.sid == "TemperworkReadsOnlyFromYourNetwork"]).condition :
      c.test == "NotIpAddress" && c.variable == "aws:SourceIp" && toset(c.values) == toset(["203.0.113.0/24", "198.51.100.7/32"])
    ])
    error_message = "test_mode ip: temperwork's role is denied the data unless the request comes from your ranges"
  }
}

run "test_mode_open" {
  command = apply
  variables {
    test_mode = { access = "open" }
  }
  assert {
    condition     = length(aws_s3_bucket_policy.data) == 0
    error_message = "test_mode open: no bucket policy"
  }
}

run "temperwork_writes_only_the_control_bucket" {
  command = apply
  variables {
    vpc_endpoint_id = "vpce-gateway"
  }
  assert {
    condition = alltrue(flatten([for st in data.aws_iam_policy_document.temperwork.statement : [
      for r in st.resources : startswith(r, "arn:aws:s3:::acme-control/.studio/")
    ] if contains(st.actions, "s3:PutObject")]))
    error_message = "temperwork's role may put objects only under the control bucket's .studio/"
  }
  assert {
    condition = alltrue(flatten([for st in data.aws_iam_policy_document.temperwork.statement : [
      for r in st.resources : !startswith(r, "arn:aws:s3:::acme-data")
    ] if contains(st.actions, "s3:PutObject")]))
    error_message = "temperwork's role has no write access to the data bucket"
  }
  assert {
    condition     = output.worker_env.STUDIO_CONTROL_URI == "s3://acme-control/.studio/" && output.environment.control_uri == "s3://acme-control/.studio/"
    error_message = "the control URI is in the control bucket"
  }
  assert {
    condition     = output.worker_env.STUDIO_LORA_URI == "s3://acme-data/temperwork/loras/"
    error_message = "LoRAs go to the data bucket, not the control bucket"
  }
}

run "control_bucket_must_differ" {
  command = plan
  variables {
    vpc_endpoint_id = "vpce-gateway"
    control_bucket  = "acme-data"
  }
  expect_failures = [aws_iam_role.temperwork]
}

run "an_endpoint_is_required" {
  command = plan
  variables {
    vpc_endpoint_ids = []
  }
  expect_failures = [aws_iam_role.temperwork]
}

run "test_mode_ip_needs_ranges" {
  command = plan
  variables {
    test_mode = { access = "ip" }
  }
  expect_failures = [aws_iam_role.temperwork]
}

run "custom_origin" {
  command = apply
  variables {
    vpc_endpoint_id    = "vpce-gateway"
    temperwork_origins = ["https://tw.example.com"]
  }
  assert {
    condition     = tolist(aws_s3_bucket_cors_configuration.data.cors_rule)[0].allowed_origins == toset(["https://tw.example.com"])
    error_message = "temperwork_origins sets CORS"
  }
}

run "enroll_token_parameter" {
  command = apply
  variables {
    test_mode              = { access = "open" }
    enroll_token_parameter = "/temperwork/enroll-token"
  }
  assert {
    condition = one([for st in data.aws_iam_policy_document.worker.statement :
    st.resources if st.sid == "EnrollToken"]) == toset(["arn:aws:ssm:us-west-2:222222222222:parameter/temperwork/enroll-token"])
    error_message = "the workers may read the enrollment token's parameter"
  }
}

run "no_enroll_token_parameter" {
  command = apply
  variables {
    test_mode = { access = "open" }
  }
  assert {
    condition     = length([for st in data.aws_iam_policy_document.worker.statement : st if st.sid == "EnrollToken"]) == 0
    error_message = "without enroll_token_parameter the workers get no SSM access"
  }
}

run "a_queue_per_worker_entry" {
  command = apply
  variables {
    vpc_endpoint_id = "vpce-gateway"
    workers = {
      edit    = { model = "qwen-image-edit-2511", work = "inference" }
      turbo   = { model = "qwen-image-2.1-turbo", work = "inference" }
      trainer = { model = "qwen-image-edit-2511", work = "training" }
    }
    judge_worker = { models = { vl = { model = "qwen3-vl-8b" } } }
  }
  assert {
    condition = toset([for q in output.environment.queues : q.id]) == toset([
    "model:qwen-image-edit-2511", "model:qwen-image-2.1-turbo", "training:qwen-image-edit-2511", "model:qwen3-vl-8b", "judges", "api"])
    error_message = "the environment lists every queue temperwork may use, by id"
  }
  assert {
    condition = (output.judge_worker.env.STUDIO_API_QUEUE_URL == aws_sqs_queue.api.url
    && output.judge_worker.env.STUDIO_API_QUEUE_ID == "conn:acme:api")
    error_message = "the judge worker is told the api queue, under the id temperwork gives it"
  }
  assert {
    condition     = length(aws_sqs_queue.workers) == 4 && aws_sqs_queue.workers["trainer"].name == "acme-trainer.fifo"
    error_message = "each workers entry has its own queue, named after its key"
  }
  assert {
    condition = (output.workers["trainer"].env.STUDIO_TRAIN_QUEUE_ID == "conn:acme:training:qwen-image-edit-2511"
      && output.workers["edit"].env.STUDIO_QUEUE_ID == "conn:acme:model:qwen-image-edit-2511"
      && output.judge_worker.models["vl"].env.STUDIO_POD_RUNS == "grading"
    && !contains(keys(output.judge_worker.models["vl"].env), "STUDIO_QUEUE_URL"))
    error_message = "each entry's pods get the settings for their model and work"
  }
  assert {
    condition     = jsondecode(output.judge_worker.env.STUDIO_QUEUES)[0].id == "model:qwen3-vl-8b"
    error_message = "the judge worker is told the judge models' queues"
  }
}

run "temperwork_sees_but_cannot_feed_judging_queues" {
  command = apply
  variables {
    vpc_endpoint_id = "vpce-gateway"
    workers = {
      edit = { model = "qwen-image-edit-2511", work = "inference" }
    }
    judge_worker = { models = { vl = { model = "qwen3-vl-8b" } } }
  }
  assert {
    condition     = one([for st in data.aws_iam_policy_document.temperwork.statement : st.actions if st.sid == "SeeJudgingQueues"]) == toset(["sqs:GetQueueAttributes"])
    error_message = "temperwork may read the judging queues' attributes, and nothing else on them"
  }
  assert {
    condition = alltrue([for st in data.aws_iam_policy_document.temperwork.statement :
    !contains(st.actions, "sqs:SendMessage") || st.sid == "Queues"])
    error_message = "temperwork sends only through the Queues statement"
  }
  assert {
    condition     = length(one([for st in data.aws_iam_policy_document.temperwork.statement : st.resources if st.sid == "Queues"])) == 3
    error_message = "temperwork sends to the inference queue, the judges queue and the api queue, not the judging queue"
  }
}

run "duplicate_queue_ids_are_refused" {
  command = plan
  variables {
    vpc_endpoint_id = "vpce-gateway"
    workers = {
      a = { model = "qwen-image-edit-2511", work = "inference" }
      b = { model = "qwen-image-edit-2511", work = "inference" }
    }
  }
  expect_failures = [aws_sqs_queue.judges]
}

run "bedrock_models" {
  command = apply
  variables {
    vpc_endpoint_id = "vpce-gateway"
    bedrock_models  = ["anthropic.claude-haiku-*"]
  }
  assert {
    condition = toset(one([for st in data.aws_iam_policy_document.worker.statement : st.resources if st.sid == "LlmJudges"])) == toset([
      "arn:aws:bedrock:*::foundation-model/anthropic.claude-haiku-*",
      "arn:aws:bedrock:::foundation-model/anthropic.claude-haiku-*",
      "arn:aws:bedrock:*:*:inference-profile/*anthropic.claude-haiku-*",
    ])
    error_message = "the workers may call only the listed Bedrock models"
  }
}

run "default_bedrock_models" {
  command = apply
  variables {
    vpc_endpoint_id = "vpce-gateway"
  }
  assert {
    condition = toset(one([for st in data.aws_iam_policy_document.worker.statement : st.resources if st.sid == "LlmJudges"])) == toset([
      "arn:aws:bedrock:*::foundation-model/anthropic.claude-*",
      "arn:aws:bedrock:::foundation-model/anthropic.claude-*",
      "arn:aws:bedrock:*:*:inference-profile/*anthropic.claude-*",
      "arn:aws:bedrock:*::foundation-model/amazon.nova-*",
      "arn:aws:bedrock:::foundation-model/amazon.nova-*",
      "arn:aws:bedrock:*:*:inference-profile/*amazon.nova-*",
    ])
    error_message = "by default the workers may call Claude and Amazon Nova, and no other Bedrock model"
  }
}

run "no_bedrock_models" {
  command = apply
  variables {
    vpc_endpoint_id = "vpce-gateway"
    bedrock_models  = []
  }
  assert {
    condition = !anytrue(flatten([for st in data.aws_iam_policy_document.worker.statement : [
      for a in st.actions : startswith(a, "bedrock")
    ]]))
    error_message = "no bedrock_models: no Bedrock access"
  }
}

run "workers_cannot_enable_or_list_models" {
  command = apply
  variables {
    vpc_endpoint_id = "vpce-gateway"
  }
  assert {
    condition = !anytrue(flatten([for st in data.aws_iam_policy_document.worker.statement : [
      for a in st.actions : startswith(a, "aws-marketplace:") || startswith(a, "bedrock:List")
    ]]))
    error_message = "the workers' role has no AWS Marketplace access and no Bedrock list actions"
  }
}

run "workers_role_is_ec2_only" {
  command = apply
  variables {
    vpc_endpoint_id = "vpce-gateway"
  }
  assert {
    condition = length(data.aws_iam_policy_document.worker_trust.statement) == 1 && alltrue([
      for st in data.aws_iam_policy_document.worker_trust.statement :
      one(st.principals).type == "Service" && one(st.principals).identifiers == toset(["ec2.amazonaws.com"])
    ])
    error_message = "only EC2 may assume the workers' role"
  }
}

run "no_ec2_workers_by_default" {
  command = apply
  variables {
    vpc_endpoint_id = "vpce-gateway"
    workers         = { edit = { model = "qwen-image-edit-2511", work = "inference", image = "ghcr.io/example/qwen-image:customer-prod-latest" } }
  }
  assert {
    condition     = length(aws_autoscaling_group.ec2_workers) == 0 && length(aws_launch_template.ec2_workers) == 0 && output.ec2_autoscaling_groups == {}
    error_message = "instances = 0 starts no instances"
  }
  assert {
    condition     = output.worker_env.STUDIO_CONNECTION_ID == "acme" && output.worker_policy_json != "" && output.workers["edit"].queue_url != ""
    error_message = "the outputs have what workers run another way need"
  }
}

run "ec2_workers_need_their_settings" {
  command = plan
  variables {
    vpc_endpoint_id = "vpce-gateway"
    workers         = { edit = { model = "qwen-image-edit-2511", work = "inference", image = "ghcr.io/example/qwen-image:customer-prod-latest", instances = 1 } }
  }
  expect_failures = [aws_autoscaling_group.ec2_workers]
}

run "instances_need_an_image" {
  command = plan
  variables {
    vpc_endpoint_id = "vpce-gateway"
    workers         = { edit = { model = "qwen-image-edit-2511", work = "inference", instances = 1 } }
  }
  expect_failures = [aws_sqs_queue.judges]
}

run "ec2_workers" {
  command = apply
  variables {
    vpc_endpoint_id = "vpce-gateway"
    workers = {
      edit    = { model = "qwen-image-edit-2511", work = "inference", image = "ghcr.io/example/qwen-image:customer-prod-latest", instances = 2 }
      trainer = { model = "qwen-image-edit-2511", work = "training", image = "ghcr.io/example/lora-trainer:customer-prod-latest", instances = 1, instance_type = "g7e.4xlarge" }
    }
    judge_worker = {
      image     = "123456789012.dkr.ecr.us-west-2.amazonaws.com/judge-worker:customer-prod-latest"
      instances = 1
      models    = { vl = { model = "qwen3-vl-8b" } }
    }
    ec2_subnet_ids         = ["subnet-a", "subnet-b"]
    enroll_token_parameter = "/temperwork/enroll-token"
    environment_id         = "acme-prod"
  }
  assert {
    condition     = toset(keys(aws_autoscaling_group.ec2_workers)) == toset(["edit", "trainer", "judges"])
    error_message = "a group per entry with instances, and one for the judge worker; none for entries at 0"
  }
  assert {
    condition = (aws_autoscaling_group.ec2_workers["edit"].min_size == 2 && aws_autoscaling_group.ec2_workers["edit"].max_size == 2
      && aws_autoscaling_group.ec2_workers["edit"].desired_capacity == 2 && aws_launch_template.ec2_workers["trainer"].instance_type == "g7e.4xlarge"
    && aws_launch_template.ec2_workers["edit"].instance_type == "g7e.2xlarge")
    error_message = "each group keeps exactly its entry's instances, of its instance type; the default GPU fits the image models"
  }
  assert {
    condition = alltrue([for k, lt in aws_launch_template.ec2_workers :
      lt.metadata_options[0].http_put_response_hop_limit == 2 && lt.metadata_options[0].http_tokens == "required"
    && lt.instance_initiated_shutdown_behavior == "terminate" && lt.iam_instance_profile[0].name == aws_iam_instance_profile.worker.name])
    error_message = "the instances use the workers' profile, IMDSv2 with hop limit 2, and end when their workers leave"
  }
  assert {
    condition = alltrue([for want in [
      "export IDLE_S='0'", "export TOKEN_PARAM='/temperwork/enroll-token'", "export STUDIO_CONNECTION_ID='acme-prod'",
      "export POD_MODEL='qwen-image-edit-2511'", "export POD_RUNS='inference'", "export QUEUE_ID='conn:acme-prod:model:qwen-image-edit-2511'",
      "export TRAIN_QUEUE_URL=''", "export JUDGE_QUEUE_URL=''", "export REGISTRY_LOGIN='none'",
    ] : strcontains(base64decode(aws_launch_template.ec2_workers["edit"].user_data), want)])
    error_message = "an inference entry's instances serve its model on its own queue, always on"
  }
  assert {
    condition = alltrue([for want in [
      "export POD_RUNS='training'", "export TRAIN_QUEUE_ID='conn:acme-prod:training:qwen-image-edit-2511'", "export QUEUE_URL=''",
    ] : strcontains(base64decode(aws_launch_template.ec2_workers["trainer"].user_data), want)])
    error_message = "a training entry's instances take only its trainings queue"
  }
  assert {
    condition = alltrue([for want in [
      "export IMAGE=''", "export REGISTRY_LOGIN='ecr'", "model:qwen3-vl-8b",
    ] : strcontains(base64decode(aws_launch_template.ec2_workers["judges"].user_data), want)])
    error_message = "the judge worker's instances run only it, pull from ECR, and know the judge models' queues"
  }
  assert {
    condition     = length(aws_iam_role_policy_attachment.worker_ecr) == 1 && length(aws_security_group.ec2_workers) == 1
    error_message = "an ECR image gets pull access; no security groups given gets an outbound-only one"
  }
}

run "workers_take_inference_or_training" {
  command = plan
  variables {
    vpc_endpoint_id = "vpce-gateway"
    workers         = { edit = { model = "qwen-image-edit-2511", work = "judging" } }
  }
  expect_failures = [var.workers]
}

run "workers_and_judge_models_share_one_key_namespace" {
  command = plan
  variables {
    vpc_endpoint_id = "vpce-gateway"
    workers         = { vl = { model = "qwen-image-edit-2511", work = "inference" } }
    judge_worker    = { models = { vl = { model = "qwen3-vl-8b" } } }
  }
  expect_failures = [aws_sqs_queue.judges]
}

run "judge_model_on_ec2" {
  command = apply
  variables {
    vpc_endpoint_id        = "vpce-gateway"
    judge_worker           = { models = { vl = { model = "qwen3-vl-8b", image = "ghcr.io/example/qwen-vl:customer-prod-latest", instances = 1 } } }
    ec2_subnet_ids         = ["subnet-a"]
    enroll_token_parameter = "/temperwork/enroll-token"
  }
  assert {
    condition = alltrue([for want in ["export POD_RUNS='grading'", "export POD_MODEL='qwen3-vl-8b'", "export QUEUE_URL=''", "export MODEL_QUEUE_ID='conn:acme:model:qwen3-vl-8b'"] :
    strcontains(base64decode(aws_launch_template.ec2_workers["vl"].user_data), want)])
    error_message = "a judge model's instances grade on its own queue (the worker's name for judging is grading)"
  }
  assert {
    condition     = output.judge_worker.models["vl"].ec2_autoscaling_group != "" && output.judge_worker.ec2_autoscaling_group == "" && output.judge_worker.models["vl"].env.STUDIO_MODEL_QUEUE_ID == "conn:acme:model:qwen3-vl-8b"
    error_message = "the judge model runs on EC2; the judge worker itself doesn't"
  }
}

run "judge_worker_on_ec2_runs_the_api_queue" {
  command = apply
  variables {
    vpc_endpoint_id        = "vpce-gateway"
    judge_worker           = { image = "ghcr.io/example/judge-worker:customer-prod-latest", instances = 1 }
    ec2_subnet_ids         = ["subnet-a"]
    enroll_token_parameter = "/temperwork/enroll-token"
  }
  assert {
    condition = alltrue([for want in ["export API_QUEUE_URL='${aws_sqs_queue.api.url}'", "export API_QUEUE_ID='conn:acme:api'", "STUDIO_API_QUEUE_URL=\"$API_QUEUE_URL\""] :
    strcontains(base64decode(aws_launch_template.ec2_workers["judges"].user_data), want)])
    error_message = "the module's judge worker instances run the api queue too"
  }
  assert {
    condition     = contains(one([for st in data.aws_iam_policy_document.worker.statement : st.resources if st.sid == "Queues"]), aws_sqs_queue.api.arn)
    error_message = "workers may take work from the api queue"
  }
}

run "judge_worker_without_docker_by_default" {
  command = apply
  variables {
    vpc_endpoint_id        = "vpce-gateway"
    judge_worker           = { image = "ghcr.io/example/judge-worker:customer-prod-latest", instances = 1 }
    ec2_subnet_ids         = ["subnet-a"]
    enroll_token_parameter = "/temperwork/enroll-token"
  }
  assert {
    condition     = strcontains(base64decode(aws_launch_template.ec2_workers["judges"].user_data), "export JUDGE_DOCKER=''")
    error_message = "the judge worker gets its instance's Docker only when asked"
  }
  assert {
    condition     = length(aws_iam_role_policy_attachment.worker_ecr) == 0
    error_message = "no ECR access without an image there"
  }
}

run "judge_worker_with_docker_pulls_your_judge_images" {
  command = apply
  variables {
    vpc_endpoint_id = "vpce-gateway"
    judge_worker = { image = "ghcr.io/example/judge-worker:customer-prod-latest", instances = 1, docker = true,
    docker_images = ["123456789012.dkr.ecr.us-west-2.amazonaws.com/acme-judge:1", "ghcr.io/acme/judge:2"] }
    ec2_subnet_ids         = ["subnet-a"]
    enroll_token_parameter = "/temperwork/enroll-token"
  }
  assert {
    condition = alltrue([for want in ["export JUDGE_DOCKER='1'", "export JUDGE_DOCKER_IMAGES='123456789012.dkr.ecr.us-west-2.amazonaws.com/acme-judge:1 ghcr.io/acme/judge:2'"] :
    strcontains(base64decode(aws_launch_template.ec2_workers["judges"].user_data), want)])
    error_message = "docker and docker_images reach the instance"
  }
  assert {
    condition     = length(aws_iam_role_policy_attachment.worker_ecr) == 1
    error_message = "docker gives the workers' role pull access to ECR"
  }
}

run "judge_images_get_your_options_and_variables" {
  command = apply
  variables {
    vpc_endpoint_id = "vpce-gateway"
    judge_worker = { image = "ghcr.io/example/judge-worker:customer-prod-latest", instances = 1, docker = true,
    docker_args = "--gpus all", docker_env_parameter = "/acme/judge-env", docker_timeout = 7200 }
    ec2_subnet_ids         = ["subnet-a"]
    enroll_token_parameter = "/temperwork/enroll-token"
  }
  assert {
    condition = alltrue([for want in ["export JUDGE_DOCKER_ARGS='--gpus all'", "export JUDGE_DOCKER_ENV_PARAM='/acme/judge-env'", "export JUDGE_DOCKER_TIMEOUT='7200'"] :
    strcontains(base64decode(aws_launch_template.ec2_workers["judges"].user_data), want)])
    error_message = "the options, the variables' parameter and the time limit reach the instance"
  }
  assert {
    condition     = endswith(one(one([for st in data.aws_iam_policy_document.worker.statement : st.resources if st.sid == "JudgeImageEnv"])), ":parameter/acme/judge-env")
    error_message = "the workers' role may read that one parameter"
  }
}

run "docker_images_need_docker" {
  command = plan
  variables {
    vpc_endpoint_id = "vpce-gateway"
    judge_worker    = { docker_images = ["ghcr.io/acme/judge:2"] }
  }
  expect_failures = [var.judge_worker]
}

run "models_let_the_workers_read_only_those_folders" {
  command = apply
  variables {
    vpc_endpoint_id = "vpce-gateway"
    models          = { "Qwen/Qwen-Image-Edit-2511" = "s3://acme-models/hf/2511/", "acme/other" = "s3://acme-models-replica" }
  }
  assert {
    condition = toset(one([for st in data.aws_iam_policy_document.worker.statement : st if st.sid == "Models"]).resources) == toset([
    "arn:aws:s3:::acme-models/hf/2511/*", "arn:aws:s3:::acme-models-replica/*"])
    error_message = "models: the workers read each bucket's prefix, nothing else"
  }
  assert {
    condition     = one([for st in data.aws_iam_policy_document.worker.statement : st if st.sid == "Models"]).actions == toset(["s3:GetObject"])
    error_message = "models: read only"
  }
}

run "no_models_no_models_access" {
  command = apply
  variables {
    vpc_endpoint_id = "vpce-gateway"
  }
  assert {
    condition     = length([for st in data.aws_iam_policy_document.worker.statement : st if st.sid == "Models"]) == 0
    error_message = "without models the workers read no other bucket"
  }
}
