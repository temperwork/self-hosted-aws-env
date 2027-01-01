# Running workers

Workers are temperwork's compiled worker, `temperwork-worker`, packaged in container images. They run in your account with the role this repository creates. They take work from your queues, read inputs from your data bucket, write outputs back to it, update run records in the control bucket, and call temperwork.com to hold a lease for their certificate, report that they're alive, and hand back the lists of files a run made (dataset, judgement and LoRA lists: names and metadata, never file contents).

## Images

temperwork publishes the worker images on the GitHub Container Registry, public, so pulling them needs no sign-in. Each is named after the model it serves (the `model` field beside it); `qwen-vl` serves several judge models, one per instance:

| Image | Model | Work |
|---|---|---|
| `ghcr.io/temperwork/qwen-image-edit-2511` | `qwen-image-edit-2511` | `inference` |
| `ghcr.io/temperwork/qwen-image-edit-2511-trainer` | `qwen-image-edit-2511` | `training` |
| `ghcr.io/temperwork/ltx-2.5` | `ltx-2.5` | `inference` |
| `ghcr.io/temperwork/ltx-2.5-trainer` | `ltx-2.5` | `training` |
| `ghcr.io/temperwork/qwen3-tts` | `qwen3-tts` | `inference` (text to speech; fits a `g6.xlarge`) |
| `ghcr.io/temperwork/qwen-vl` | `qwen3-vl-8b`, `qwen2-audio-7b`, `qwen3.5-9b`, `qwopus-9b` | judge models (`judge_worker.models`) |
| `ghcr.io/temperwork/judge-worker` | | the judge worker (`judge_worker.image`) |

Use their `customer-prod-latest` tags, or a `customer-prod-sha-<commit>` tag to pin one build: those images trust only temperwork.com's certificate root. The workers' subnets must reach `ghcr.io` and `pkg-containers.githubusercontent.com` (where it serves the layers). If many instances pull from behind one NAT address and GitHub throttles them, log the instances in to `ghcr.io` with any GitHub account's token that can read packages.

The images contain only temperwork's worker, the model's runtime and their dependencies; model weights download when a worker starts, under their authors' licenses. Each image carries its license and the third-party notices in `/usr/share/doc/temperwork/`.

## Workers, models and queues

Each worker image serves **one model** and does **one kind of work**, on that model's own queue:

| | What it does | Its queue's id |
|---|---|---|
| `workers` entry, `work = "inference"` | Runs pipeline steps on the model | `model:<model>` |
| `workers` entry, `work = "training"` | Trains LoRAs for the model | `training:<model>` |
| `judge_worker.models` entry | A judge model you host, judging the files of LLM judge steps | `model:<model>` |
| `judge_worker` | The judge worker: runs judges, and hands LLM steps to your judge models | `judges` |
| `judge_worker` (always) | The same judge worker: runs pipeline steps on a provider's model (Claude, OpenAI) | `api` |

temperwork sends work only to the queues your environment lists (the `environment` output), so it never sends work for a model you don't run.

```hcl
workers = {
  edit    = { model = "qwen-image-edit-2511", work = "inference", image = "ghcr.io/temperwork/qwen-image-edit-2511:customer-prod-latest", instances = 1 }
  trainer = { model = "qwen-image-edit-2511", work = "training", image = "ghcr.io/temperwork/qwen-image-edit-2511-trainer:customer-prod-latest", instance_type = "g7e.4xlarge" }
}
judge_worker = {
  image     = "ghcr.io/temperwork/judge-worker:customer-prod-latest"
  instances = 1
  models    = { vl = { model = "qwen3-vl-8b", image = "ghcr.io/temperwork/qwen-vl:customer-prod-latest" } }
}
```

The key of each entry (`edit`, `trainer`, `vl`) names its queue, `<name>-<key>.fifo`, and its EC2 resources, `<name>-tw-<key>`. Keys are 1 to 20 lowercase letters, digits or hyphens, and are shared between `workers` and `judge_worker.models`, so they must differ.

| Field | Default | |
|---|---|---|
| `model` | (required) | The model, as temperwork names it |
| `work` | (required) | `workers` only: `inference` or `training` |
| `image` | `""` | The worker image (required with `instances`) |
| `instances` | `0` | Always-on EC2 instances running it. 0: run it your own way |
| `instance_type` | `workers`: `g7e.2xlarge`<br>`judge_worker.models`: `g6e.xlarge` | One pod per GPU. See [Choosing an instance type](#choosing-an-instance-type) |
| `volume_size` | `200` | GB. Models take 40 to 70 GB unless the instance has local NVMe |
| `ami_id` | latest Deep Learning Base GPU AMI (Amazon Linux 2023) | Needs Docker and the NVIDIA container toolkit |

### Choosing an instance type

| You run | Instance type |
|---|---|
| Qwen Image Edit or LTX-2.5 (`inference`) | `g7e.2xlarge`, the default |
| Training LoRAs on either (`training`) | `g7e.4xlarge`: set it, the default has too little memory |
| Qwen3-TTS only | `g6e.xlarge` or `g6.xlarge`, which cost less |
| A judge model you host, `qwen3-vl-8b` or `qwen2-audio-7b` | `g6e.xlarge`, the default |

If you don't plan to run the image or video models, set a smaller `instance_type`. Your account also needs the EC2 quota for G instances: a `g7e.2xlarge` counts as 8 vCPUs.

`judge_worker` itself takes `image`, `instances` (default 0), `instance_type` (default `m7i.large`: it needs no GPU), `volume_size` (30) and `ami_id` (default: the latest Amazon Linux 2023). Without a judge model of its own, an LLM step on that model calls the model's API.

## Your own judge images

A judge's Automation step can run a Docker image of yours ([what the image reads and writes](https://temperwork.com/docs/your-own-judge-image)). The judge worker starts it, so it needs its instance's Docker, which is off by default:

```hcl
judge_worker = {
  image         = "ghcr.io/temperwork/judge-worker:customer-prod-latest"
  instances     = 1
  docker        = true
  docker_images = ["123456789012.dkr.ecr.us-west-2.amazonaws.com/acme-judge:1"]
}
```

| Field | Default | |
|---|---|---|
| `docker` | `false` | Gives the judge worker its instance's Docker |
| `docker_images` | `[]` | Optional: images to pull when an instance starts, so the first judge that uses one needn't wait |
| `docker_env_parameter` | `""` | An SSM parameter (SecureString) of `NAME=value` lines, given to your images as environment variables, such as API keys |
| `docker_args` | `""` | More `docker run` options for your images, such as `--gpus all`, `--memory 8g` or `--network none` |
| `docker_timeout` | `1800` | Seconds an image may take over a step's files. Past it the container is removed |

- With `docker = true` the judge worker controls Docker on its instance, which amounts to root there. Give it an instance that does nothing else (the module's judge worker has one to itself).
- Your images run as ordinary containers, with the network and a writable disk. temperwork doesn't restrict what they do: use images you trust. Anyone who can edit a judge in this environment chooses which image runs.
- On the module's instances an image can also get the workers' role from the instance, and so read and write your data bucket. To stop that, set `docker_args = "--network none"`, which takes away the network too. For more AWS access, attach a policy to `worker_role_name`.
- For a GPU, give `judge_worker` a GPU `instance_type`, an `ami_id` with the NVIDIA container toolkit and a larger `volume_size`, and set `docker_args = "--gpus all"`.
- The variables are read when an instance starts. After changing them, replace the instance.
- Running without the sandbox, `docker_args` and `docker_env_parameter` need a judge worker image published after December 31, 2026. Earlier ones run your images with no network and a read-only disk.
- A judge's step names the image, and it is pulled the first time a judge uses it: from Amazon ECR with the workers' role (`docker = true` gives it read access to ECR), or from any public registry. For a repository in another AWS account, its policy must let that role pull. The module can't sign in to other private registries: copy the image to ECR.
- A judge worker started before this release of the module pulls an ECR image only if it is in `docker_images`. Replace the instance to get the newest judge worker.
- A tag is pulled once per instance. Publish a change under a new tag, and name it in the judge.
- On your own instances, set `JUDGE_DOCKER=1` and the other `JUDGE_DOCKER_` settings in `ec2-user-data.sh`. On ECS Fargate, or on Kubernetes without a Docker socket, the judge worker runs temperwork's judges only.

## The enrollment token

On the environment's card in temperwork, choose **⋯ → Make an enrollment token**. A worker uses it once, on its first start, to get its certificate. Store it in SSM Parameter Store, not in user data:

```bash
aws ssm put-parameter --name /temperwork/enroll-token --type SecureString --value '<token>'
```

Then set `enroll_token_parameter = "/temperwork/enroll-token"`, so the workers' role can read it.

## Three ways to run them

| | What runs | When to use |
|---|---|---|
| [**`instances` in the module**](#ec2-workers-from-the-module) | Always-on EC2 instances the module keeps running | The simplest setup: set a number and apply |
| [**Your own EC2 instances**](#your-own-ec2-instances) | Instances you launch with the module's user data script; each powers off when its queue is empty | You want to pay only while there's work, or scale your own way |
| [**Anything else**](#running-workers-another-way) | The images on ECS, Kubernetes, GPUs outside AWS... | You already run containers somewhere |

You can mix them: each entry decides for itself.

## Model weights from your own S3

By default a pod downloads its model's weights (40 to 70 GB) from Hugging Face the first time it starts on an instance, and keeps them in the instance's `/workspace` after that. To copy them from your own S3 instead (faster in the same region, and no Hugging Face access needed), give each model's folder in `models`:

```hcl
models = {
  "Qwen/Qwen-Image-Edit-2511"                   = "s3://acme-models/qwen-image-edit-2511/"
  "prithivMLmods/Qwen-Image-Edit-Rapid-AIO-V19" = "s3://acme-models/rapid-aio-v19/"
}
```

Each folder holds the repo's files as Hugging Face has them, e.g. `hf download Qwen/Qwen-Image-Edit-2511 --local-dir qwen-image-edit-2511 && aws s3 sync qwen-image-edit-2511 s3://acme-models/qwen-image-edit-2511/ --exclude '.cache/*'` (a Hugging Face cache's `models--<org>--<name>/` folder works too). Each worker image is built for one revision of each model and carries every file's checksum (copy that revision: `hf download <repo> --revision <commit> --local-dir ...`; a pod that finds another names the revision it wants in its error): the pod checks each file it copies, and a model with a file missing or not matching fails the pod with an error naming the file (the pod is reported failed; nothing falls back to Hugging Face). The module lets the workers' role read those folders (read only; a bucket in another account also needs its bucket policy to allow the role), passes them to the EC2 workers (`MODELS` in `ec2-user-data.sh`), and adds `STUDIO_MODELS` to `worker_env` for workers you run your own way. A model not listed comes from Hugging Face.

## EC2 workers from the module

Give an entry, a judge model or `judge_worker` `instances` > 0, set `enroll_token_parameter` and `ec2_subnet_ids` (`examples/complete` fills those in), and apply. For each, the module keeps that many instances running in an Auto Scaling group, each with one pod per GPU serving the entry's model on its queue. The workers stay up waiting for work, so **you pay for the instances while they run**, whether or not there's work. Set `instances = 0` to stop them.

| Input | Default | |
|---|---|---|
| `ec2_subnet_ids` | (required) | Must reach temperwork.com, the image registry, Hugging Face (unless `models` has every model) and S3 |
| `ec2_security_group_ids` | `[]` | Empty: one with no inbound and all outbound |
| `environment_id` | `name` | The id you gave the environment in temperwork |

An image in ECR gets pull access automatically. Changing an entry updates its launch template; running instances keep the old one until they're replaced.

## Your own EC2 instances

[`modules/temperwork/ec2-user-data.sh`](../modules/temperwork/ec2-user-data.sh) (`terraform output ec2_user_data_path`) is the same script the module uses. Fill in the settings block at its top from `terraform output worker_env` and the entry's settings in `terraform output workers`, then launch a GPU instance on the **AWS Deep Learning Base GPU AMI (Amazon Linux 2023)**:

```bash
aws ec2 run-instances \
  --image-id <dlami-id> --instance-type g7e.2xlarge \
  --iam-instance-profile Name=$(terraform output -raw worker_instance_profile) \
  --subnet-id <subnet> --security-group-ids <sg> \
  --metadata-options HttpTokens=required,HttpPutResponseHopLimit=2 \
  --instance-initiated-shutdown-behavior terminate \
  --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeSize=200}' \
  --user-data file://$(terraform output -raw ec2_user_data_path)
```

- `HttpPutResponseHopLimit=2` lets the containers reach the instance profile's credentials.
- Each worker leaves once its queue has been empty for `IDLE_S` (default 600 s), and then the instance powers off. With `terminate`, it's gone, so you pay only while there's work.
- Start instances when work waits, based on queue depth (`ApproximateNumberOfMessagesVisible`): by hand, or with your own scaling. temperwork doesn't start workers in your account.

To pull from a copy in your own ECR instead, set `REGISTRY_LOGIN='ecr'` in the script and attach `AmazonEC2ContainerRegistryReadOnly` to `terraform output worker_role_name`.

## Running workers another way

The images aren't tied to EC2. Leave an entry's `instances` at 0 and run its image however you like. Whatever runs it, a worker only needs to reach:

- **Its queue**: it takes work from it.
- **The control bucket**: it reads the run records the control plane wrote and updates them.
- **The data bucket**: it reads inputs and writes outputs.
- **temperwork.com**: it enrolls, holds a lease for its certificate, sends a heartbeat, and hands back the file lists of the runs it finishes (names and metadata only). If temperwork.com doesn't take those, the worker writes them to the control bucket instead.
- **The judge worker only, with the Claude API or OpenAI's models**: `api.anthropic.com` and `api.openai.com` (through a NAT gateway or proxy if it runs in a private subnet). Claude via your Bedrock needs neither.

The control plane only talks to the queues, the control bucket and the worker's own calls, so it doesn't matter to temperwork where your workers run. The module's outputs have everything a worker needs:

| Output | |
|---|---|
| `worker_env` | What every worker needs (add `STUDIO_ENROLL_TOKEN`) |
| `workers` | Each entry's queue, and its pods' settings (`env`: the model, the kind of work, the queue's URL and id) |
| `judge_worker` | The judge worker's settings (`env`: the judges queue, the api queue and the judge models' queues), and each judge model like a `workers` entry (`models`) |
| `worker_policy_json` | The workers' IAM policy. Attach it to the role or user your workers run as (the `<name>-tw-worker` role trusts only EC2) |
| `queues` | Each queue's URL and ARN, by id |
| `data_bucket_arn`, `control_bucket_arn` | The buckets |

## Troubleshooting

| Symptom | Check |
|---|---|
| Worker exits right away | Its log. Common causes: an expired or used enrollment token, or no route to temperwork.com |
| Runs stay queued | A worker is running for **that** queue, and holds a lease (its card on the Environments page lists enrolled workers) |
| `AccessDenied` on S3 from a worker | The worker is using the `<name>-tw-worker` role. On EC2, the metadata hop limit is 2 |
| LLM judge steps or Claude steps fail | With Claude via your Bedrock: the Anthropic models are enabled in Bedrock (Model access) in your region, and in the regions of the US or global inference profiles you use; workers can't enable them. With the Claude API: the environment keeps an Anthropic key, and the judge worker reaches `api.anthropic.com` |
| Claude or OpenAI models show as unavailable | The environment lists the `api` queue (paste the `environment` output again after upgrading the module), and the judge worker runs with `STUDIO_API_QUEUE_URL` (the `judge_worker` output's `env`) |
| Files don't load in temperwork | See [browser-access.md](browser-access.md) |
