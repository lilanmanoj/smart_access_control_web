#!/usr/bin/env bash
#
# Smart Access Control — EC2 user-data. Runs once, as root, on first boot.
#
# Turns a bare Amazon Linux 2023 arm64 instance into a host that can run
# aws/deploy.sh. It installs nothing application-specific: no PHP, no MySQL
# client, no Composer. Those all live in the image.
#
# Usable as user data once AWS_REGION below is right. The S3 bucket is not set
# here: the first deploy records it in /etc/smart-access.conf, from the
# DEPLOY_BUCKET repository variable. Output lands in
# /var/log/cloud-init-output.log.
#
set -euxo pipefail

# --------------------------------------------------------------------- config
AWS_REGION=ap-south-1
ECR_REPO=smart-access-control
SSM_ENV_PARAM=/smart-access/prod/env
COMPOSE_VERSION=v2.32.4
# -----------------------------------------------------------------------------

# deploy.sh appends DEPLOY_BUCKET and S3_PREFIX on the first deploy.
cat > /etc/smart-access.conf <<CONF
AWS_REGION=${AWS_REGION}
ECR_REPO=${ECR_REPO}
SSM_ENV_PARAM=${SSM_ENV_PARAM}
CONF
chmod 644 /etc/smart-access.conf

dnf -q -y update
dnf -q -y install docker jq

# Amazon Linux 2023 packages Docker but not the Compose v2 plugin.
install -d /usr/libexec/docker/cli-plugins
curl -fsSL \
  "https://github.com/docker/compose/releases/download/${COMPOSE_VERSION}/docker-compose-linux-aarch64" \
  -o /usr/libexec/docker/cli-plugins/docker-compose
chmod +x /usr/libexec/docker/cli-plugins/docker-compose

systemctl enable --now docker
usermod -aG docker ec2-user

# ---------------------------------------------------------------------------
# Swap. 2 GiB of RAM across six containers has little headroom, and the
# process the kernel picks when it runs out is whichever is largest — MySQL.
# Swap turns an OOM kill into a slow minute.
# ---------------------------------------------------------------------------
if [ ! -f /swapfile ]; then
    fallocate -l 2G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=2048
    chmod 600 /swapfile
    mkswap /swapfile
    swapon /swapfile
    echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

# Swap as a safety net, not as routine storage.
echo 'vm.swappiness=10' > /etc/sysctl.d/99-smart-access.conf
sysctl -p /etc/sysctl.d/99-smart-access.conf

# ---------------------------------------------------------------------------
# Docker's own log and image growth, on a 30 GB root volume.
# ---------------------------------------------------------------------------
cat > /etc/docker/daemon.json <<'JSON'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" },
  "live-restore": true
}
JSON
systemctl restart docker

# ---------------------------------------------------------------------------
# Each deploy unpacks its release bundle from S3 under releases/ and installs
# the compose file and configuration into /opt/smart-access.
# ---------------------------------------------------------------------------
install -d -m 755 /opt/smart-access /opt/smart-access/releases

# ---------------------------------------------------------------------------
# Nightly database backup to S3. The script arrives with the first deploy; the
# unit is skipped quietly until then.
# ---------------------------------------------------------------------------
cat > /etc/systemd/system/smart-access-backup.service <<'UNIT'
[Unit]
Description=Smart Access Control - MySQL backup to S3
After=docker.service
Requires=docker.service
ConditionPathExists=/opt/smart-access/aws/backup-mysql.sh

[Service]
Type=oneshot
ExecStart=/opt/smart-access/aws/backup-mysql.sh
StandardOutput=journal
StandardError=journal
UNIT

cat > /etc/systemd/system/smart-access-backup.timer <<'UNIT'
[Unit]
Description=Smart Access Control - nightly MySQL backup

[Timer]
# 02:40 UTC is 08:10 in Asia/Colombo — after the 03:15 and 03:45 UTC
# scheduled jobs would have run, and nowhere near a working day.
OnCalendar=*-*-* 02:40:00
Persistent=true
RandomizedDelaySec=300

[Install]
WantedBy=timers.target
UNIT

systemctl daemon-reload
systemctl enable --now smart-access-backup.timer

# ---------------------------------------------------------------------------
# Unattended security patching. A box on the public internet that nobody logs
# into is a box nobody patches.
# ---------------------------------------------------------------------------
dnf -q -y install dnf-automatic
sed -i 's/^upgrade_type.*/upgrade_type = security/;s/^apply_updates.*/apply_updates = yes/' \
    /etc/dnf/automatic.conf
systemctl enable --now dnf-automatic.timer

echo "bootstrap complete — run the GitHub workflow to deploy"
