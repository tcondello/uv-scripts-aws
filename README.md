# uv-scripts-aws

> One-file Python recipes that **read a dataset from the Hugging Face Hub, run it on a managed AWS EC2 GPU instance, and push the results back to the Hub** — without writing a notebook, without installing anything beyond `uv`, the `aws` CLI, and `hf auth login`.

This is the **AWS-EC2 sibling** of [`tcondello/uv-scripts-colab`](https://github.com/tcondello/uv-scripts-colab). Same recipes, same UX, different transport: a thin bash wrapper that spins up a real EC2 GPU instance, ships the recipe + your HF token over SSH, streams live progress back to your terminal, and **always terminates the instance on exit**.

> ⚠️ **Every `bin/ec2-hf-run` invocation launches a real EC2 GPU instance that costs ~$0.80/hr while running.** The wrapper terminates the instance on exit and the instance also self-terminates after `EC2_MAX_MINUTES` (default 180) as a backstop. **Set an AWS Budgets alert at $20/month** before you start using this. Audit + leak-cleanup commands are at the bottom of this README.

## The marquee example

Same `embed-dataset.py` recipe we use on Colab. Same env-var-driven config. Same output schema:

```bash
INPUT_DATASET=stanfordnlp/sst2 \
OUTPUT_DATASET=your-username/sst2-MiniLM-embeddings \
LIMIT=1000 \
bin/ec2-hf-run recipes/embed-dataset.py
```

This will:
1. Look up the Ubuntu 24.04 AMI for your region via SSM Parameter Store
2. Find or create the managed security group, refresh its ingress to your current public IP
3. Find or create the managed key pair (persists `.pem` to `~/.ssh/uv-scripts-aws.pem`)
4. Launch a `g6.xlarge` (L4 GPU, 24 GB VRAM) — ~$0.80/hr in `us-east-1`
5. Wait ~3 min for the NVIDIA driver bootstrap + cloud-init
6. SSH in, set HF_TOKEN + your config env vars, run `uv run /tmp/recipe.py`
7. Stream Rich progress back to your terminal
8. Recipe runs `sudo shutdown -h now` on completion → instance terminates → wrapper trap also terminates as belt-and-suspenders

## Quickstart

**1. Install [uv](https://docs.astral.sh/uv/getting-started/installation/) and the [AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html):**

```bash
curl -LsSf https://astral.sh/uv/install.sh | sh
# AWS CLI v2: https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html
```

**2. Configure AWS auth.** Any of these work — the wrapper just calls `aws sts get-caller-identity` to preflight:

```bash
aws configure              # access keys
aws sso login --profile X  # SSO
```

**3. Log into Hugging Face once** (write-scoped token from https://huggingface.co/settings/tokens):

```bash
hf auth login
```

The wrapper reads the cached token from `~/.cache/huggingface/token` and writes it to a 600-perm `.env` file on the remote instance — your token never appears in process arg lists.

**4. Sync the recipes** from the Colab repo (recipe files are identical — only the wrapper differs):

```bash
make sync-recipes   # cp ../uv-scripts-colab/recipes/*.py recipes/
```

**5. Run a recipe:**

```bash
bin/ec2-hf-run recipes/hello-gpu.py
```

### You don't need to clone

`bin/ec2-hf-run` accepts an http(s):// URL as the recipe argument, just like the Colab variant:

```bash
INPUT_DATASET=stanfordnlp/sst2 \
OUTPUT_DATASET=your-username/sst2-MiniLM-embeddings \
LIMIT=1000 \
bin/ec2-hf-run https://raw.githubusercontent.com/tcondello/uv-scripts-aws/main/recipes/embed-dataset.py
```

Recipes hosted as raw files on HF dataset repos, gists, etc. all work — the wrapper just `curl`s the file.

## What's a recipe?

The same UV scripts that work in `uv-scripts-colab`. A single Python file with a [PEP 723](https://peps.python.org/pep-0723/) metadata block:

```python
# /// script
# requires-python = ">=3.10"
# dependencies = ["datasets", "transformers", "torch"]
# ///
```

On the EC2 host, `uv run` actually honors PEP 723 (unlike Colab's Jupyter kernel where deps are installed via a pip shim) — so deps are pinned and the recipes' `_ensure_deps()` becomes a no-op fast path. Every recipe reads config from env vars and pushes outputs back to the Hub.

## Recipes

Synced from [`uv-scripts-colab`](https://github.com/tcondello/uv-scripts-colab); use `make diff-recipes` to check for drift.

| Recipe | What it does |
|---|---|
| `recipes/hello-gpu.py` | Smoke test — GPU info + distilbert sentiment over N rows. |
| `recipes/embed-dataset.py` | Text embeddings via `sentence-transformers` → HF dataset. |
| `recipes/clip-embed.py` | Image embeddings via SigLIP/CLIP (parallel URL fetch) → HF dataset. |
| `recipes/gliner-pii.py` | Zero-shot PII extraction via GLiNER → HF dataset. |
| `recipes/whisper-transcribe.py` | Audio → text via Whisper-large-v3 → HF dataset. |
| `recipes/dataset-stats.py` | Per-column profiling + markdown report (CPU-only). |
| `recipes/vlm-detect.py` | VLM-as-labeller object detection (Qwen2.5-VL) → HF dataset. |

## The `ec2-hf-run` wrapper

The whole tool is `bin/ec2-hf-run` plus its boto3 helper `bin/_ec2_prep.py` plus `bootstrap/user-data.sh`. The flow:

1. **Recipe resolution** — accept a local file path or an `http(s)://` URL (URL recipes are `curl`'d to a temp file).
2. **HF token** — read from `~/.cache/huggingface/token`.
3. **AWS preflight** — `aws sts get-caller-identity` — fail fast with one-line guidance if creds are missing/expired.
4. **Infra prep** (via `uv run bin/_ec2_prep.py`) — SSM lookup for Ubuntu 24.04 AMI, idempotent security group with port-22 ingress refreshed to your current IP, idempotent managed key pair.
5. **Launch** — `aws ec2 run-instances` with `--instance-initiated-shutdown-behavior terminate` (so `sudo shutdown -h` actually destroys the instance) and 100 GB gp3 root volume with `DeleteOnTermination=true`.
6. **Wait** for SSH + NVIDIA driver ready (polls `boot-finished` AND `nvidia-smi`).
7. **Ship** — `scp` a `.env` file (chmod 600, built via Python+`json.dumps` for bulletproof escaping) + the recipe itself.
8. **Execute** — `ssh -tt` to attach a PTY (so Rich progress bars render), `source` the env, `uv run` the recipe, `sudo shutdown -h now` on completion.
9. **Cleanup trap** — on `EXIT/INT/TERM`, the wrapper calls `aws ec2 terminate-instances` (idempotent — the instance has probably already self-terminated).

### Knobs

| Env var | Default | Purpose |
|---|---|---|
| `EC2_INSTANCE_TYPE` | `g6.xlarge` | GPU instance type (`g4dn.xlarge` for T4 parity with Colab, `g5.xlarge`, `g6.2xlarge`, etc.) |
| `AWS_REGION` | `us-east-1` | Region to launch in |
| `EC2_MAX_MINUTES` | `180` | Hard-cap shutdown timer (belt-and-suspenders) |
| `KEEP_INSTANCE` | `0` | If `1`, don't terminate on exit (for debugging) |
| `FORWARD_ENV` | (empty) | Whitespace-separated extra env vars to forward |

### Whitelisted recipe-config env vars

Mirrors `uv-scripts-colab`'s `colab-hf-run`, so the recipes themselves are 100% transport-portable:

`INPUT_DATASET, OUTPUT_DATASET, DATASET, TEXT_COLUMN, IMAGE_COLUMN, AUDIO_COLUMN, MODEL_ID, BATCH_SIZE, LIMIT, N_ROWS, SPLIT, WHISPER_LANGUAGE, TASK, CHUNK_LENGTH_S, ENTITY_TYPES, THRESHOLD, MAX_TEXT_CHARS, TOP_N, FETCH_WORKERS, FETCH_TIMEOUT, DETECT_PROMPT, MAX_NEW_TOKENS, TEMPERATURE`.

Add more with `FORWARD_ENV="VAR1 VAR2"`.

## Two-tier terminate safety

EC2 doesn't auto-shutdown. Forgotten instances cost real money. The wrapper has **three independent paths to shutdown**, any one of which kills the instance:

1. **Wrapper `cleanup` trap** on `EXIT INT TERM` → `aws ec2 terminate-instances`. Catches normal exit, Ctrl-C, SIGTERM.
2. **Instance-side `sudo shutdown -h now`** as the last command of the recipe execution. With `--instance-initiated-shutdown-behavior=terminate` at launch, this actually destroys the instance. Catches: wrapper crashes, SSH drops, laptop sleeps, SSO session expires.
3. **`shutdown -h +$EC2_MAX_MINUTES`** queued at boot by `user-data.sh`. Default 180 min. Catches: every other thing we forgot.

You can verify it's working:
```bash
# Send a wrapper invocation to background, kill it with -9 mid-run
bin/ec2-hf-run recipes/hello-gpu.py &
PID=$!
sleep 60
kill -9 $PID

# Within EC2_MAX_MINUTES (or sooner via recipe-side shutdown), expect:
aws ec2 describe-instances \
  --filters Name=tag:uv-scripts-aws,Values=managed \
            Name=instance-state-name,Values=running \
  --query 'Reservations[*].Instances[*].InstanceId' --output text
# (empty)
```

## Required IAM permissions

Minimum permissions for the IAM principal running `ec2-hf-run`:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": [
      "ec2:RunInstances",
      "ec2:TerminateInstances",
      "ec2:DescribeInstances",
      "ec2:DescribeImages",
      "ec2:DescribeTags",
      "ec2:DescribeSecurityGroups",
      "ec2:CreateSecurityGroup",
      "ec2:AuthorizeSecurityGroupIngress",
      "ec2:RevokeSecurityGroupIngress",
      "ec2:DescribeKeyPairs",
      "ec2:CreateKeyPair",
      "ec2:DeleteKeyPair",
      "ec2:CreateTags",
      "ssm:GetParameter",
      "sts:GetCallerIdentity"
    ],
    "Resource": "*"
  }]
}
```

For a tighter posture, scope `Resource` by tag (`aws:ResourceTag/uv-scripts-aws: managed`) on the EC2 actions.

## Audit + leak cleanup

```bash
# List any running uv-scripts-aws instances:
aws ec2 describe-instances \
  --filters Name=tag:uv-scripts-aws,Values=managed \
            Name=instance-state-name,Values=running \
  --query 'Reservations[*].Instances[*].[InstanceId,LaunchTime,InstanceType]' \
  --output table

# Nuke them all:
aws ec2 describe-instances \
  --filters Name=tag:uv-scripts-aws,Values=managed \
            Name=instance-state-name,Values=running \
  --query 'Reservations[*].Instances[*].InstanceId' --output text \
  | xargs -r aws ec2 terminate-instances --instance-ids
```

## Known gotchas

These will bite you. Documenting up front:

- **AMI is region-pinned.** SSM Parameter Store lookup uses the launching region. Set `AWS_REGION` explicitly; don't rely on profile defaults that may target a region where you don't have quota.
- **NVIDIA driver bootstrap takes ~3 min on first launch.** The wrapper polls past `boot-finished` AND `nvidia-smi`-ready, not just `instance-running`. If you hit a "never ready" timeout, the cause is almost always in `/var/log/user-data.log` on the instance (ssh in with `KEEP_INSTANCE=1` to inspect).
- **Fresh AWS accounts have 0-vCPU quota for `g6` family.** First `RunInstances` will fail with `VcpuLimitExceeded`. Request a quota increase:
  ```bash
  aws service-quotas request-service-quota-increase \
    --service-code ec2 --quota-code L-DB2E81BA --desired-value 8
  ```
- **SG port-22 rule must follow your IP.** The boto3 helper revokes any stale tcp/22 rules and adds one for your current public IP on every run. If you're behind a CGNAT or your ISP rotates IPs aggressively, you may hit the SG ingress-count cap (60); manual cleanup is just `aws ec2 revoke-security-group-ingress`.
- **Default Ubuntu AMI root is 8 GB.** We override to 100 GB gp3 + `DeleteOnTermination=true`. Don't drop the override unless you know your recipe doesn't download Whisper-large-v3 or similar.
- **`ssh -tt` needs PTY**, but that means stdin redirection breaks. The wrapper `scp`s the recipe as a file (not piped via stdin like the Colab variant) and runs `uv run /tmp/recipe.py`.
- **`aws sso login` sessions expire mid-run.** The instance keeps running fine (recipe is on EC2), but the wrapper's cleanup `terminate-instances` call will fail. The instance-side `shutdown -h +N` covers this.
- **EBS volumes leak if `DeleteOnTermination` is dropped.** We set it explicitly in `--block-device-mappings`. If you customize that flag, audit periodically: `aws ec2 describe-volumes --filters Name=status,Values=available`.

## How it compares

|  | `uv-scripts-colab` | `uv-scripts-aws` (this repo) |
|---|---|---|
| Remote runner | `bin/colab-hf-run RECIPE` | `bin/ec2-hf-run RECIPE` |
| Hardware | NVIDIA T4 / L4 / A100 / H100 (Colab fleet) | NVIDIA T4 / L4 / A10G / A100 / H100 (EC2: g4dn, g5, g6, p3, p4, p5) |
| Billing | Colab compute units | Pay-per-second EC2 on-demand |
| Auth | Google OAuth + cached HF token | AWS standard credential chain + cached HF token |
| Reads URL directly? | Yes | Yes |
| PEP 723 honored? | No (Colab's Jupyter kernel) — recipes self-install via pip shim | Yes (`uv run` honors it natively on the EC2 host) |
| Cost discipline | Compute units cap you | **You** cap you (read the safety section above) |

The recipes themselves are 100% portable between the two — same code, same env vars, same output schema.

## For AI agents

[`skills/uv-recipes-aws/SKILL.md`](skills/uv-recipes-aws/SKILL.md) teaches a Claude / Cursor / Agent SDK how to pick the right recipe, set the right env vars, and run it on EC2. Drop it into your agent's skills directory.

## Where this goes next

- **Spot instance support** (opt-in via `EC2_SPOT=1`) — 50-70% cheaper for tolerant workloads, with the 2-minute interruption caveat.
- **Pre-baked AMI** snapshot to skip the 3-min driver install on every launch.
- **SageMaker recipes** — the `uv-scripts-aws` name leaves room for non-EC2 backends under the same umbrella.
- **Multi-GPU recipes** for `p4d`/`p5` instances (Mixtral fine-tunes, big VLM evals).

## License

[Apache 2.0](LICENSE).
