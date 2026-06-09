#!/usr/bin/env bash
# cert_diagnostic.sh - read-only check of the origin TLS cert on a remote host
#
# Designed for diagnosing Cloudflare 526 ("Invalid SSL certificate") and
# similar CDN origin-cert errors without needing interactive SSH.
#
# All inputs come from environment variables (set by the calling composite
# action). Defaults match the DarojaAI Traefik layout, but the script
# works for any reverse-proxy container serving PEM certs from a host
# bind mount.
#
# Required env:
#   SERVER_IP       - server to SSH into
#   PUBLIC_HOST     - hostname to verify SAN against + direct probe target
#   RUNNER_USER     - SSH user (default: root)
# Optional env (with defaults matching the DarojaAI Traefik layout):
#   CERT_DIR             - host cert dir (default: /opt/twenty-crm/traefik/certs)
#   CONTAINER_NAME       - reverse proxy container (default: traefik)
#   CONTAINER_CERT_PATH  - cert path inside the container (default: /etc/traefik/certs)
#   INSTANCE_YML_PATH    - host path to rendered proxy config (e.g. darojaai.yml).
#                         Empty/unset to skip section 8.
#
# Sections reported (all read-only, no host state changes):
#   0. Host OpenSSL version
#   1. Cert files on host
#   2. Cert subject / issuer / dates
#   3. Cert SAN
#   4. Private key validity
#   5. Key/cert public-key match (OpenSSL 1.x and 3.x compatible)
#   6. What the reverse-proxy container sees at the cert path
#   6b. First lines of cert INSIDE the container
#   7. Last reverse-proxy log lines mentioning cert/tls/error
#   8. Rendered instance yml TLS block (skipped if INSTANCE_YML_PATH unset)
#   9. Direct origin:443 probe from the runner (the CDN's view)
#
# Exit code is always 0 - this is a diagnostic, not a gate.

set -uo pipefail

# Required
: "${SERVER_IP:?SERVER_IP is required}"
: "${PUBLIC_HOST:?PUBLIC_HOST is required}"

# Defaults
RUNNER_USER="${RUNNER_USER:-root}"
CERT_DIR="${CERT_DIR:-/opt/twenty-crm/traefik/certs}"
CONTAINER_NAME="${CONTAINER_NAME:-traefik}"
CONTAINER_CERT_PATH="${CONTAINER_CERT_PATH:-/etc/traefik/certs}"
INSTANCE_YML_PATH="${INSTANCE_YML_PATH:-}"

SSH_OPTS="-o StrictHostKeyChecking=no -o ConnectTimeout=15 -o BatchMode=yes"

hr() { printf '\n=== %s ===\n' "$*"; }
run() {
  local label="$1"; shift
  local cmd="$1"; shift
  hr "$label"
  echo "\$ $cmd"
  ssh $SSH_OPTS "${RUNNER_USER}@${SERVER_IP}" "$cmd" 2>&1 || echo "(ssh exited $?)"
}

echo "Diagnostic target: $SERVER_IP  public host: $PUBLIC_HOST"
echo "Container: $CONTAINER_NAME  cert_dir: $CERT_DIR  container_cert_path: $CONTAINER_CERT_PATH"
[ -n "$INSTANCE_YML_PATH" ] && echo "Instance yml: $INSTANCE_YML_PATH" || echo "Instance yml: (skipped)"

# 0. OpenSSL version
hr "0. Host OpenSSL version"
echo "\$ openssl version"
ssh $SSH_OPTS "${RUNNER_USER}@${SERVER_IP}" "openssl version" 2>&1 || echo "(ssh exited $?)"

# 1. File presence
hr "1. Cert files on host ($CERT_DIR)"
ssh $SSH_OPTS "${RUNNER_USER}@${SERVER_IP}" "ls -la $CERT_DIR/ 2>&1 || echo 'directory missing'"

# 2. Cert subject/issuer/dates
run "2. Cert subject/issuer/dates" \
  "if [ -f $CERT_DIR/origin.pem ]; then openssl x509 -in $CERT_DIR/origin.pem -noout -subject -issuer -dates 2>&1; else echo 'origin.pem missing'; fi"

# 3. Cert SAN
run "3. Cert SAN (Subject Alternative Names)" \
  "if [ -f $CERT_DIR/origin.pem ]; then openssl x509 -in $CERT_DIR/origin.pem -noout -ext subjectAltName 2>&1 || echo 'no SAN extension'; else echo 'origin.pem missing'; fi"

# 4. Key validity
run "4. Private key validity" \
  "if [ -f $CERT_DIR/origin.key ]; then openssl pkey -in $CERT_DIR/origin.key -noout -check 2>&1; else echo 'origin.key missing'; fi"

# 5. Key/cert public-key match (OpenSSL 1.x and 3.x compatible)
run "5. Key/cert match (public key comparison)" \
  "if [ -f $CERT_DIR/origin.pem ] && [ -f $CERT_DIR/origin.key ]; then \
     CERT_PUB=\$(openssl x509 -in $CERT_DIR/origin.pem -noout -pubkey 2>/dev/null | openssl sha256); \
     KEY_PUB=\$(openssl pkey -in $CERT_DIR/origin.key -pubout 2>/dev/null | openssl sha256); \
     echo \"cert pubkey sha256: \$CERT_PUB\"; \
     echo \"key  pubkey sha256: \$KEY_PUB\"; \
     if [ -z \"\$CERT_PUB\" ] || [ -z \"\$KEY_PUB\" ]; then echo 'INCONCLUSIVE - could not extract one or both public keys'; \
     elif [ \"\$CERT_PUB\" = \"\$KEY_PUB\" ]; then echo 'MATCH - cert and key are a valid pair'; \
     else echo 'MISMATCH - cert and key are NOT a pair (swapped, wrong key, or different generations)'; fi; \
   else echo 'cannot compare - one or both files missing'; fi"

# 6. What the reverse-proxy container sees
run "6. What the $CONTAINER_NAME container sees at $CONTAINER_CERT_PATH/" \
  "docker exec $CONTAINER_NAME ls -la $CONTAINER_CERT_PATH/ 2>&1 || echo 'cannot exec into $CONTAINER_NAME'"

run "6b. First lines of cert INSIDE the $CONTAINER_NAME container" \
  "docker exec $CONTAINER_NAME head -2 $CONTAINER_CERT_PATH/origin.pem 2>&1 || echo 'no cert in container'"

# 7. Reverse-proxy logs
run "7. Last 50 $CONTAINER_NAME log lines mentioning cert/tls/error" \
  "docker logs $CONTAINER_NAME --tail 200 2>&1 | grep -iE 'cert|tls|origin|error|listener' | tail -30 || echo 'no matching log lines'"

# 8. Rendered instance yml TLS block (optional)
if [ -n "$INSTANCE_YML_PATH" ]; then
  run "8. Rendered instance yml TLS block on host" \
    "grep -A 3 'tls:' $INSTANCE_YML_PATH 2>&1 || echo 'instance yml not found'"
else
  hr "8. Rendered instance yml TLS block on host"
  echo "(skipped: INSTANCE_YML_PATH not set)"
fi

# 9. Direct origin:443 from the runner
hr "9. Direct origin:443 from the runner (CDN's view)"
echo "\$ curl -sk --resolve $PUBLIC_HOST:443:$SERVER_IP https://$PUBLIC_HOST/ -o /dev/null -w 'HTTP %{http_code}\\n'"
curl -sk --resolve "$PUBLIC_HOST:443:$SERVER_IP" "https://$PUBLIC_HOST/" -o /dev/null -w 'HTTP %{http_code}\n' --max-time 10 2>&1 || echo "(curl failed)"

hr "Diagnostic complete"
