#!/usr/bin/env bash
#
# Smart Access Control — deploy one build onto this instance.
#
#   sudo /opt/smart-access/aws/deploy.sh <git-sha>
#
# Invoked by GitHub Actions through SSM Run Command, and safe to run by hand
# over an SSM session. It is idempotent: running it twice with the same sha
# converges on the same state.
#
# The sha identifies both halves of a release: the image tag in ECR, and the
# bundle in S3 (s3://$DEPLOY_BUCKET/$S3_PREFIX/releases/<sha>.tar.gz) holding
# docker-compose.aws.yml, the configuration it mounts, and this script. Pinning
# both to one sha is what makes a rollback a single argument.
#
# The workflow unpacks the bundle and runs the copy of this script inside it,
# with DEPLOY_BUCKET and S3_PREFIX set. Run from anywhere else, the script
# fetches the bundle itself and hands over to the copy inside.
#
set -euo pipefail

SHA="${1:?usage: deploy.sh <git-sha>}"
[[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || { echo "[deploy] FATAL: '$SHA' is not a full 40-character commit sha" >&2; exit 1; }

APP_DIR=/opt/smart-access
RELEASE="$APP_DIR/releases/$SHA"
KEEP_RELEASES=5
CONF=/etc/smart-access.conf
COMPOSE=(docker compose --env-file "$APP_DIR/compose.env" -f "$APP_DIR/docker-compose.aws.yml")

# Read what the caller passed before sourcing the conf, which holds the last
# recorded pair, so a value from the workflow wins over an older one.
NEW_BUCKET="${DEPLOY_BUCKET:-}"
NEW_PREFIX="${S3_PREFIX:-}"

# shellcheck source=/dev/null
. "$CONF"   # AWS_REGION, ECR_REPO, SSM_ENV_PARAM (+ DEPLOY_BUCKET, S3_PREFIX once recorded)

log() { printf '[deploy] %s\n' "$*"; }

# ---------------------------------------------------------------------------
# 0. Where this project's objects live in the shared S3 bucket. Recorded in the
#    conf for the nightly backup, and so that a deploy run by hand reuses it.
# ---------------------------------------------------------------------------
if [ -n "$NEW_BUCKET" ] || [ -n "$NEW_PREFIX" ]; then
    [[ "$NEW_BUCKET" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] \
        || { log "FATAL: DEPLOY_BUCKET='$NEW_BUCKET' is not a valid bucket name"; exit 1; }
    [[ "$NEW_PREFIX" =~ ^[A-Za-z0-9_.-]+$ ]] \
        || { log "FATAL: S3_PREFIX='$NEW_PREFIX' is not a valid prefix"; exit 1; }

    # Compare with the file, not with the sourced variables: those keep the
    # passed-in values when the file has none. BACKUP_BUCKET is the retired
    # name of a bucket this project used to have to itself.
    recorded=$(grep -E '^(DEPLOY_BUCKET|S3_PREFIX|BACKUP_BUCKET)=' "$CONF" || true)
    if [ "$recorded" != "$(printf 'DEPLOY_BUCKET=%s\nS3_PREFIX=%s' "$NEW_BUCKET" "$NEW_PREFIX")" ]; then
        sed -i -E '/^(DEPLOY_BUCKET|S3_PREFIX|BACKUP_BUCKET)=/d' "$CONF"
        printf 'DEPLOY_BUCKET=%s\nS3_PREFIX=%s\n' "$NEW_BUCKET" "$NEW_PREFIX" >> "$CONF"
        log "recorded s3://${NEW_BUCKET}/${NEW_PREFIX}/ in $CONF"
    fi
    DEPLOY_BUCKET="$NEW_BUCKET" S3_PREFIX="$NEW_PREFIX"
fi
: "${DEPLOY_BUCKET:?not passed in and not recorded in $CONF - deploy through the workflow, or set DEPLOY_BUCKET and S3_PREFIX}"
: "${S3_PREFIX:?not passed in and not recorded in $CONF}"

# ---------------------------------------------------------------------------
# 1. The release. Always continue in the copy of this script that belongs to
#    the sha being deployed, not in whichever one was installed last.
# ---------------------------------------------------------------------------
if [ "$(cd "$(dirname "$0")/.." && pwd -P)" != "$(readlink -m "$RELEASE")" ]; then
    log "fetching the release bundle for ${SHA:0:7}"
    mkdir -p "$RELEASE"
    aws s3 cp "s3://${DEPLOY_BUCKET}/${S3_PREFIX}/releases/${SHA}.tar.gz" - \
        --region "$AWS_REGION" --only-show-errors | tar -xz -C "$RELEASE"
    exec bash "$RELEASE/aws/deploy.sh" "$SHA"
fi

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
REGISTRY="${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
IMAGE="${REGISTRY}/${ECR_REPO}:${SHA}"

cd "$APP_DIR"

# Install the compose file, the configuration it mounts and these scripts into
# APP_DIR. Not run from releases/<sha> directly: the bind-mount paths would then
# change with every release, and Compose would recreate MySQL each time. Only
# files that differ are replaced. No application code here; that is in the image.
log "installing the files of ${SHA:0:7}"
while IFS= read -r -d '' file; do
    [ -f "$APP_DIR/$file" ] \
        && [ "$(sha256sum < "$RELEASE/$file")" = "$(sha256sum < "$APP_DIR/$file")" ] \
        || install -D -m "$(stat -c %a "$RELEASE/$file")" "$RELEASE/$file" "$APP_DIR/$file"
done < <(cd "$RELEASE" && find docker-compose.aws.yml aws docker -type f -print0)

# ---------------------------------------------------------------------------
# 2. Configuration. The single source of truth is the SSM parameter, so a
#    replacement instance configures itself and no secret survives on a
#    detached volume longer than the instance does.
# ---------------------------------------------------------------------------
log "fetching .env from $SSM_ENV_PARAM"
umask 077
aws ssm get-parameter \
    --name "$SSM_ENV_PARAM" \
    --with-decryption \
    --region "$AWS_REGION" \
    --query 'Parameter.Value' --output text > "$APP_DIR/.env.new"

if ! grep -qE '^APP_KEY=base64:' "$APP_DIR/.env.new"; then
    log "FATAL: the parameter does not contain an APP_KEY. Refusing to deploy."
    rm -f "$APP_DIR/.env.new"
    exit 1
fi

mv "$APP_DIR/.env.new" "$APP_DIR/.env"
chmod 600 "$APP_DIR/.env"

# Compose reads this for ${APP_IMAGE} and the Caddy site address. It is kept
# separate from .env so that Compose never interpolates application secrets —
# a '$' in a password would otherwise be eaten.
{
    echo "APP_IMAGE=${IMAGE}"
    grep -E '^(SITE_ADDRESS|ACME_EMAIL)=' "$APP_DIR/.env" || true
} > "$APP_DIR/compose.env"

# ---------------------------------------------------------------------------
# 3. Pull and roll. `up -d` recreates only what changed; Redis and MySQL keep
#    running, so a deploy does not drop the queue or close every connection.
# ---------------------------------------------------------------------------
log "logging in to $REGISTRY"
aws ecr get-login-password --region "$AWS_REGION" \
    | docker login --username AWS --password-stdin "$REGISTRY"

log "pulling $IMAGE"
"${COMPOSE[@]}" pull --quiet app

log "starting"
"${COMPOSE[@]}" up -d --remove-orphans

# ---------------------------------------------------------------------------
# 4. Verify. The app container runs the migrations on boot, so this waits on
#    real readiness rather than on the container merely existing.
#
#    The probe runs *inside* the app container rather than against
#    http://127.0.0.1 on the host. Once SITE_ADDRESS is a hostname rather than
#    ":80", Caddy serves only that hostname and answers a loopback request with
#    404 — so a host-side probe would fail against a completely healthy stack
#    and every deploy after the domain cutover would report failure.
# ---------------------------------------------------------------------------
log "waiting for the application to answer /up"
for attempt in $(seq 1 60); do
    if "${COMPOSE[@]}" exec -T app curl -fsS --max-time 5 http://127.0.0.1/up >/dev/null 2>&1; then
        log "application healthy after $((attempt * 5))s"
        break
    fi

    if [ "$attempt" -eq 60 ]; then
        log "FATAL: /up never answered. Recent application output:"
        "${COMPOSE[@]}" logs --tail 80 app caddy
        exit 1
    fi

    sleep 5
done

# Caddy's side of it. Checked through the public site address, because that is
# the only name Caddy answers for once one is configured. Advisory only: DNS
# and certificate issuance can legitimately still be settling right after a
# cutover, and that is not a reason to fail a deploy whose app is healthy.
SITE=$(grep -E '^SITE_ADDRESS=' "$APP_DIR/.env" | head -n1 | cut -d= -f2- | tr -d '"' | cut -d, -f1)

if [ -n "$SITE" ] && [ "${SITE#:}" = "$SITE" ]; then
    if curl -fsS --max-time 10 -H "Host: ${SITE}" http://127.0.0.1/up >/dev/null 2>&1; then
        log "caddy is serving ${SITE}"
    else
        log "NOTE: caddy did not answer for ${SITE} yet — DNS or the certificate may still be settling"
    fi
else
    curl -fsS --max-time 10 http://127.0.0.1/up >/dev/null 2>&1 \
        && log "caddy is serving on :80" \
        || log "NOTE: caddy did not answer on :80 yet"
fi

# ---------------------------------------------------------------------------
# 5. MQTT doorbell (device API 1.4.0). Idempotent: lets the backend publish
#    doorbells on the broker. Advisory, like the Caddy check: with the broker
#    down panels simply keep polling /health, which is no reason to fail a
#    deploy whose application is healthy.
# ---------------------------------------------------------------------------
if grep -qE '^MQTT_ENABLED=(true|1)\b' "$APP_DIR/.env"; then
    if "${COMPOSE[@]}" exec -T app php artisan mqtt:bootstrap; then
        log "mqtt broker ready"
    else
        log "NOTE: mqtt:bootstrap failed — panels stay on /health polling. Check: ${COMPOSE[*]} logs mosquitto"
    fi
fi

# ---------------------------------------------------------------------------
# 6. Housekeeping. A rollback past the last few releases downloads its bundle
#    from S3 again.
# ---------------------------------------------------------------------------
docker image prune -af --filter 'until=72h' >/dev/null 2>&1 || true
touch "$RELEASE"
find "$APP_DIR/releases" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %p\n' \
    | sort -rn | tail -n +$((KEEP_RELEASES + 1)) | cut -d' ' -f2- \
    | while IFS= read -r old; do rm -rf -- "$old"; done

log "deployed ${SHA}"
