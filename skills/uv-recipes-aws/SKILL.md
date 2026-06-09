---
name: uv-recipes-aws
description: "Run self-contained UV-script recipes over Hugging Face datasets on an ephemeral AWS EC2 GPU instance using `bin/ec2-hf-run`. Each recipe reads a Hub dataset and writes a new one. The wrapper launches a g6.xlarge L4 GPU (~$0.80/hr) by default, ships the recipe + a secure env file over SSH, streams live progress back, and guarantees instance termination via a three-path safety mechanism (wrapper trap + instance-initiated-shutdown-behavior + cloud-init hard cap). Same recipe library as the Colab variant: text/image embeddings, GLiNER PII NER, Whisper transcription, VLM object detection, dataset profiling. Use when the user has AWS credentials and wants to run a GPU recipe on EC2 with cost discipline. Costs real money per second — recipes ALL auto-terminate the instance on success/failure/dropped-SSH. Recipes live in `recipes/`; the wrapper accepts either a local path or http(s):// URL."
---

# uv-recipes-aws

A recipe is one self-contained Python file (a [PEP 723](https://peps.python.org/pep-0723/) [UV script](https://docs.astral.sh/uv/guides/scripts/)) that reads a Hugging Face dataset and writes a new one. Recipes take config via env vars and run on an ephemeral AWS EC2 GPU through a thin bash + boto3 wrapper.

The repo: [`tcondello/uv-scripts-aws`](https://github.com/tcondello/uv-scripts-aws).

## ⚠️ Cost discipline up front

**Every `bin/ec2-hf-run` invocation launches a real EC2 GPU instance that costs ~$0.80/hr while running.** Three independent safety mechanisms terminate the instance:
1. Wrapper `trap cleanup EXIT INT TERM` → `aws ec2 terminate-instances`
2. Recipe ends with `sudo shutdown -h now` (works because instances launch with `--instance-initiated-shutdown-behavior terminate`)
3. Cloud-init queues `shutdown -h +EC2_MAX_MINUTES` at boot (default 180 min hard cap)

If any one of these fires, the instance dies. **Always run `aws ec2 describe-instances --filters Name=tag:uv-scripts-aws,Values=managed Name=instance-state-name,Values=running` after a session to check for leaks.** Set an AWS Budgets alert at $20/month before using this in earnest.

## Requires

- **`uv`** — `curl -LsSf https://astral.sh/uv/install.sh | sh`. The recipes use PEP 723 metadata blocks and `uv run` honors them on the EC2 host. The infra helper `bin/_ec2_prep.py` is also a UV script (its only dep is `boto3`), so the local machine doesn't need boto3 globally installed.
- **AWS CLI v2** — https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html. The wrapper calls `aws sts get-caller-identity` to preflight credentials. Any auth mechanism works (`aws configure`, `aws sso login`, IAM env vars).
- **Hugging Face auth** — `hf auth login` with a write-scoped token. The wrapper reads the cached token from `~/.cache/huggingface/token` and ships it to the remote instance in a chmod-600 `.env` file.
- **IAM permissions** — see the JSON block in the repo's README. Roughly: `ec2:RunInstances/TerminateInstances/Describe*/Authorize*/Revoke*/CreateKeyPair`, `ssm:GetParameter`, `sts:GetCallerIdentity`.
- **EC2 GPU quota** — fresh AWS accounts often have 0 vCPU for the `g6` family. First failure surfaces `VcpuLimitExceeded`; request a quota increase via `aws service-quotas request-service-quota-increase --service-code ec2 --quota-code L-DB2E81BA --desired-value 8`.

## Run a recipe

The wrapper accepts a local file path or an `http(s)://` URL (URL recipes are `curl`'d to a temp file):

```bash
# From a clone of the repo:
INPUT_DATASET=stanfordnlp/sst2 \
OUTPUT_DATASET=you/sst2-MiniLM-embeddings \
LIMIT=1000 \
bin/ec2-hf-run recipes/embed-dataset.py

# Directly from the published raw URL — no clone needed:
INPUT_DATASET=stanfordnlp/sst2 \
OUTPUT_DATASET=you/sst2-MiniLM-embeddings \
LIMIT=1000 \
ec2-hf-run https://raw.githubusercontent.com/tcondello/uv-scripts-aws/main/recipes/embed-dataset.py
```

### How the wrapper works

1. **Resolve recipe** — local path or `http(s)://` URL (curl to tmp file).
2. **Read HF token** from `~/.cache/huggingface/token`.
3. **AWS preflight** — `aws sts get-caller-identity`; fail fast with one-liner if creds are missing/expired.
4. **Infra prep** (`uv run bin/_ec2_prep.py`) — SSM lookup for Ubuntu 24.04 AMI, idempotent SG with port-22 ingress refreshed to current public IP, idempotent managed key pair (`~/.ssh/uv-scripts-aws.pem`).
5. **Launch** — `aws ec2 run-instances` with `--instance-initiated-shutdown-behavior terminate` + 100 GB gp3 `DeleteOnTermination=true` + tagged for audit.
6. **Wait** — poll for `boot-finished` AND `nvidia-smi` ready (~3 min on first launch due to driver install).
7. **Ship** — `scp` env + recipe to `/tmp/recipe.env` (chmod 600) and `/tmp/recipe.py`.
8. **Execute** — `ssh -tt` (PTY → Rich progress renders), `source` env, `uv run`, then `sudo shutdown -h now`.
9. **Cleanup trap** — `aws ec2 terminate-instances` on EXIT/INT/TERM (idempotent — instance has usually already shut down).

## Knobs

| Env var | Default | Purpose |
|---|---|---|
| `EC2_INSTANCE_TYPE` | `g6.xlarge` | Override GPU. `g4dn.xlarge` (T4, $0.53/hr), `g5.xlarge` (A10G, $1.00/hr), `g6.2xlarge`, `p3.2xlarge`, `p4d.24xlarge`. |
| `AWS_REGION` | `us-east-1` | Region to launch in. AMI lookup is regional. |
| `EC2_MAX_MINUTES` | `180` | Hard-cap shutdown timer baked into user-data. |
| `KEEP_INSTANCE` | `0` | If `1`, skip terminate-on-exit. Use to debug user-data failures. |
| `FORWARD_ENV` | (empty) | Whitespace-separated extra env vars to forward to the remote. |

## Recipe inventory

```
recipes/
  hello-gpu.py          smoke test: GPU info + distilbert sentiment over N rows
  embed-dataset.py      sentence-transformers text embeddings → HF dataset
  clip-embed.py         SigLIP/CLIP image embeddings (parallel URL fetch) → HF dataset
  gliner-pii.py         zero-shot PII extraction with GLiNER → HF dataset
  whisper-transcribe.py Whisper-large-v3 audio → text transcripts → HF dataset
  dataset-stats.py      per-column profiling + markdown report (CPU-only)
  vlm-detect.py         VLM object detection (Qwen2.5-VL-3B default) → HF dataset
```

These are identical to [`uv-scripts-colab/recipes/`](https://github.com/tcondello/uv-scripts-colab/tree/main/recipes). `make sync-recipes` re-copies; `make diff-recipes` checks for drift.

## Compose a pipeline

Each recipe's output dataset is the next recipe's input — handoff happens through the Hub, not local files:

```
text dataset    →  embed-dataset.py     →  text-embeddings dataset
image dataset   →  clip-embed.py        →  image-embeddings dataset
audio dataset   →  whisper-transcribe   →  transcripts dataset
free-form text  →  gliner-pii.py        →  PII-tagged dataset
image dataset   →  vlm-detect.py        →  bounding-box-annotated dataset
any dataset     →  dataset-stats.py     →  profile (markdown report + column-stats table)
```

A pipeline can also fork (embed once, then dump to a vector DB with a local script). Storage is intentionally Hub-resident — no scratch space on the ephemeral EC2 instance survives.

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

- **AMI is region-pinned.** SSM Parameter Store lookup uses the launching region. Set `AWS_REGION` explicitly; profile defaults that target a no-quota region cause `VcpuLimitExceeded`.
- **First-launch NVIDIA driver bootstrap is ~3 min.** Wrapper polls past `boot-finished` AND `nvidia-smi`-ready, not just `instance-running`. If you ever see "instance never reached SSH+driver ready state", inspect `/var/log/user-data.log` on the instance (re-run with `KEEP_INSTANCE=1` first).
- **Fresh AWS accounts have 0-vCPU quota for `g6`.** Surface `VcpuLimitExceeded` → tell user to request quota.
- **SG port-22 rule must follow your IP.** `_ec2_prep.py` revokes stale rules on every run to avoid the 60-rule SG cap.
- **Disk fills on big models.** Default Ubuntu AMI root is 8 GB; we override to 100 GB gp3 + `DeleteOnTermination=true`. Don't drop the override.
- **`ssh -tt` needs PTY**, so stdin redirection breaks. The wrapper `scp`s the recipe as a file (not piped via stdin) and `uv run`s it.
- **`aws sso login` sessions expire mid-run.** The recipe keeps running on EC2; only the wrapper's cleanup call fails. Instance-side `shutdown -h +N` covers this — but verify with the audit command afterward.
- **Spot instances can be reclaimed mid-run with a 2-min warning.** Spot is NOT enabled by default; opt in only for tolerant short jobs. The recipes don't checkpoint, so a spot interruption loses all in-flight work.

## Write a new recipe

Same template as the Colab variant — recipes are transport-agnostic:

```python
# /// script
# requires-python = ">=3.10"
# dependencies = [
#   "datasets>=3.0",
#   "torch>=2.4",
#   "huggingface-hub>=0.25",
#   "rich>=13.0",
#   # ... your model-specific deps
# ]
# ///
"""docstring documenting env vars + example invocation."""
import os, subprocess, sys

def _ensure_deps():
    # On EC2 with `uv run`, PEP 723 deps are honored at run-time so this
    # is usually a no-op fast path. Keep it for parity with the Colab variant.
    try:
        import datasets, torch, rich  # noqa: F401
    except ImportError:
        subprocess.check_call([sys.executable, "-m", "pip", "install", "-q",
                               "datasets>=3.0", "torch>=2.4", "rich>=13.0"])

def _cfg(name, *, default=None, pos=None):
    """env var → positional arg (skip kernel json paths) → default."""
    if name in os.environ and os.environ[name]:
        return os.environ[name]
    if pos is not None and pos < len(sys.argv) and not sys.argv[pos].endswith(".json"):
        return sys.argv[pos]
    return default

def main():
    _ensure_deps()
    # ...
```

To plumb a new env var through the wrapper, add it to `FORWARD_ENV="MY_VAR"` or edit `DEFAULT_FORWARD` in `bin/ec2-hf-run`.

## If a recipe fails

Triage order (most common → least):

- **`aws sts get-caller-identity` fails** → `aws configure` or `aws sso login`.
- **`VcpuLimitExceeded`** → quota request (see Requires).
- **Instance launches but never reaches "ready"** → re-run with `KEEP_INSTANCE=1`, then `ssh -i ~/.ssh/uv-scripts-aws.pem ubuntu@<ip> sudo cat /var/log/user-data.log` for the bootstrap log.
- **403 Forbidden on `push_to_hub`** → HF token's namespace doesn't match `OUTPUT_DATASET`. `hf auth whoami` to find your actual username.
- **CUDA OOM** → reduce `BATCH_SIZE`, or move up `EC2_INSTANCE_TYPE=g6.2xlarge` (more VRAM) or `g6.4xlarge`.
- **Spot interruption** (only if `EC2_SPOT=1` is set) → re-run on on-demand.
- **Recipe exit code is non-zero but dataset is on Hub** → recipe completed, kernel-side shutdown raced. Trust the Hub.
- **Leaked instance after a kill** → use the audit + cleanup commands above. Belt-and-suspenders shutdown should prevent this but check anyway.

If a recipe is genuinely broken after triage, open an issue at https://github.com/tcondello/uv-scripts-aws/issues with: recipe URL, exact env-var invocation (with **tokens redacted**), a public input dataset that reproduces it, and stderr tail.
