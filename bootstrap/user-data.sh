#!/usr/bin/env bash
# user-data.sh — cloud-init bootstrap for uv-scripts-aws EC2 instances.
#
# Runs once on instance launch (before the wrapper SSHes in). Three jobs:
#   1. Schedule a hard-cap shutdown (belt-and-suspenders against runaway costs).
#   2. Install the NVIDIA driver (Ubuntu 24.04's nvidia-driver-550-server).
#   3. Install `uv` as the `ubuntu` user so the recipe can `uv run`.
#
# Marker file `/var/lib/cloud/instance/boot-finished` is what the wrapper polls
# for to know we're done.

set -eux
exec > >(tee -a /var/log/user-data.log) 2>&1

# --- 1. Hard-cap shutdown (read MaxMinutes from the instance tag) -----------
# IMDSv2: get a token, then read metadata. The MaxMinutes tag is set by the
# wrapper at launch time. Default 180 if for any reason we can't read it.
TOKEN=$(curl -sX PUT 'http://169.254.169.254/latest/api/token' \
  -H 'X-aws-ec2-metadata-token-ttl-seconds: 21600')
IID=$(curl -sH "X-aws-ec2-metadata-token: $TOKEN" \
  http://169.254.169.254/latest/meta-data/instance-id)
REGION=$(curl -sH "X-aws-ec2-metadata-token: $TOKEN" \
  http://169.254.169.254/latest/meta-data/placement/region)

# awscli is needed for the tag lookup (installed below — but the v1 awscli that
# ships in Ubuntu is fine for this one call). We install it first, separately,
# so the shutdown timer is armed before the slow nvidia-driver install starts.
DEBIAN_FRONTEND=noninteractive apt-get update -y
DEBIAN_FRONTEND=noninteractive apt-get install -y curl awscli

MAX=$(aws ec2 describe-tags --region "$REGION" \
  --filters "Name=resource-id,Values=$IID" "Name=key,Values=MaxMinutes" \
  --query 'Tags[0].Value' --output text 2>/dev/null || echo 180)
echo "[user-data] scheduling hard-cap shutdown in ${MAX}m"
shutdown -h +"$MAX" &

# --- 2. NVIDIA driver + build tools -----------------------------------------
# nvidia-driver-550-server is the headless/server build (no X11 / display
# packages). Slower than the Deep Learning AMI's pre-baked drivers, but no
# region-pinning and no licensing surcharge. ~3 minutes typical.
DEBIAN_FRONTEND=noninteractive apt-get install -y \
  build-essential \
  ca-certificates \
  nvidia-driver-550-server

# --- 3. uv for the ubuntu user ----------------------------------------------
sudo -u ubuntu bash -c 'curl -LsSf https://astral.sh/uv/install.sh | sh'
# Make sure uv is on PATH for interactive + non-interactive ssh sessions.
echo 'export PATH=$HOME/.local/bin:$PATH' >> /home/ubuntu/.bashrc
echo 'export PATH=$HOME/.local/bin:$PATH' >> /home/ubuntu/.profile

# --- Marker ------------------------------------------------------------------
# Cloud-init creates `boot-finished` itself when user-data completes, but we
# touch it explicitly to be defensive. The wrapper additionally polls
# `nvidia-smi` so it knows the driver is up, not just that cloud-init exited.
touch /var/lib/cloud/instance/boot-finished
echo "[user-data] bootstrap complete"
