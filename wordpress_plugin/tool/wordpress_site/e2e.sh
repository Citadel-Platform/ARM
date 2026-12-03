#!/usr/bin/env bash
# Builds the ARM test site and points the citadel-arm plugin at an ingest.
# Idempotent. The ingest must be reachable from the container (use
# http://host.docker.internal:<port> for one on this machine) and from the
# browser (start Chrome with --host-resolver-rules="MAP host.docker.internal
# 127.0.0.1").
#
#   ./e2e.sh <client-id> <ingest-key> <ingest-url> [target]
set -euo pipefail
cd "$(dirname "$0")"

client="${1:?client id}"
key="${2:?ingest key}"
ingest="${3:?ingest url}"
target="${4:-}"
site="http://localhost:8796"
wp() { docker compose run --rm -T cli wp "$@"; }

# The plugin exactly as the zip ships it, SDK included.
rm -rf build && mkdir -p build
node ../build_zip.mjs build/citadel-arm.zip >/dev/null
(cd build && unzip -q citadel-arm.zip)
docker compose up -d db wordpress >/dev/null
for _ in $(seq 1 60); do
  wp db check >/dev/null 2>&1 && break
  sleep 2
done
if ! wp core is-installed 2>/dev/null; then
  password="$(openssl rand -base64 18)"
  wp core install --url="$site" --title="Citadel ARM test site" \
    --admin_user=operator --admin_password="$password" \
    --admin_email=operator@example.invalid --skip-email >/dev/null
  echo "admin: operator / $password (printed once)"
fi
wp plugin activate citadel-arm >/dev/null
wp option update citadel_arm --format=json \
  "{\"client_id\":\"$client\",\"ingest_key\":\"$key\",\"ingest_url\":\"$ingest\",\"target\":\"$target\",\"environment\":\"staging\",\"ticket_prompt\":true}" >/dev/null
wp eval 'Citadel_Arm_Server::refresh_site();' >/dev/null
echo "site: $site"
