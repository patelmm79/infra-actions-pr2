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
#                         Empty/unset to skip sections 8a/8b.
#
# Sections reported (all read-only, no host state changes):
#   0.  Host OpenSSL version
#   1.  Cert files on host
#   2.  Cert subject / issuer / dates
#   3.  Cert SAN
#   4.  Private key validity
#   5.  Key/cert public-key match (OpenSSL 1.x and 3.x compatible)
#   6.  What the reverse-proxy container sees at the cert path
#   6b. First lines of cert INSIDE the container
#   7.  Last reverse-proxy log lines mentioning cert/tls/error
#   7b. Traefik API: loaded routers and services (definitive check for
#       whether the file provider actually loaded the rendered yml)
#   8a. Rendered instance yml: full content + existence (skipped if INSTANCE_YML_PATH unset)
#   8b. Rendered instance yml: TLS block (skipped if INSTANCE_YML_PATH unset)
#   9.  Direct origin:443 probe from the runner (HTTP code)
#   9b. Direct origin:443 probe from the runner: cert being served
#       (with SNI=$PUBLIC_HOST), compared by pubkey sha256 to the cert on
#       disk. MATCH means Traefik is serving the expected cert; MISMATCH
#       means Traefik is serving a different cert (likely its auto-generated
#       default) even though the right cert is on disk - the diagnostic
#       finding that explains a 526 with a correct-looking cert+key pair.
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
# Pipe through awk to grab just the hash (last field), not the full
# 'SHA2-256(stdin)= hash' line, so the comparison isn't sensitive to
# the OpenSSL version's output prefix.
run "5. Key/cert match (public key comparison)" \
  "if [ -f $CERT_DIR/origin.pem ] && [ -f $CERT_DIR/origin.key ]; then \
     CERT_PUB=\$(openssl x509 -in $CERT_DIR/origin.pem -noout -pubkey 2>/dev/null | openssl sha256 | awk '{print \$NF}'); \
     KEY_PUB=\$(openssl pkey -in $CERT_DIR/origin.key -pubout 2>/dev/null | openssl sha256 | awk '{print \$NF}'); \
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
run "7. Last $CONTAINER_NAME log lines mentioning cert/tls/error" \
  "docker logs $CONTAINER_NAME --tail 200 2>&1 | grep -iE 'cert|tls|origin|error|listener|provider' | tail -30 || echo 'no matching log lines'"

# 7b. File provider view: what the file provider can actually see.
# Definitive check for whether the file provider loaded the rendered
# yml. The Traefik image is Alpine-based and minimal (no wget/curl),
# so we use tools that are guaranteed to be available: ls -R for
# the directory tree, and grep on the Traefik logs for file-provider
# messages. If the yml is in the tree but not in the logs, the file
# provider isn't picking it up (subdirectory not recursed, syntax
# error, or Traefik hasn't reloaded).
run "7b. File provider view: yml files visible to Traefik + file-provider log lines" \
  "echo '--- yml files visible to file provider (recursive ls of /etc/traefik/) ---'; docker exec $CONTAINER_NAME ls -R /etc/traefik/ 2>&1 || echo '(ls failed)'; echo; echo '--- Traefik log lines mentioning file/provider ---'; docker logs $CONTAINER_NAME --tail 300 2>&1 | grep -iE 'file provider|file.*loaded|file.*error|providers.file|loaded file|configuration loaded' | tail -30 || echo '(no file/provider log lines)'"

# 8a/8b. Rendered instance yml (optional)
if [ -n "$INSTANCE_YML_PATH" ]; then
  run "8a. Rendered instance yml on host (full content)" \
    "if [ -f $INSTANCE_YML_PATH ]; then cat $INSTANCE_YML_PATH; else echo 'FILE NOT FOUND: $INSTANCE_YML_PATH'; echo '(the deploy renders this from the .tpl; missing file means deploy has not run for this env, or the render path is wrong)'; fi"

  run "8b. Rendered instance yml TLS block (3 lines of context)" \
    "if [ -f $INSTANCE_YML_PATH ]; then grep -A 3 'tls:' $INSTANCE_YML_PATH 2>&1 || echo 'no tls: block in file'; else echo 'instance yml not found'; fi"
else
  hr "8a. Rendered instance yml on host (full content)"
  echo "(skipped: INSTANCE_YML_PATH not set)"
  hr "8b. Rendered instance yml TLS block"
  echo "(skipped: INSTANCE_YML_PATH not set)"
fi

# 9. Direct origin:443 from the runner - HTTP code
hr "9. Direct origin:443 from the runner (CDN's view) - HTTP code"
echo "\$ curl -sk --resolve $PUBLIC_HOST:443:$SERVER_IP https://$PUBLIC_HOST/ -o /dev/null -w 'HTTP %{http_code}\\n'"
curl -sk --resolve "$PUBLIC_HOST:443:$SERVER_IP" "https://$PUBLIC_HOST/" -o /dev/null -w 'HTTP %{http_code}\n' --max-time 10 2>&1 || echo "(curl failed)"

# 9b. Direct origin:443 from the runner - cert being served
# Compare pubkey sha256 (not the full 'SHA2-256(stdin)= hash' line, which
# differs in prefix between OpenSSL 1.x and 3.x). Pipe through awk to grab
# just the last field. Note: the awk in the DISK_PUB SSH command below
# uses \$NF (escaped) to prevent the local shell from expanding $NF
# inside the double-quoted SSH command.
hr "9b. Direct origin:443 from the runner - cert being served (SNI=$PUBLIC_HOST)"
SERVED_CERT_TEXT=$(echo | timeout 10 openssl s_client -connect "$SERVER_IP:443" -servername "$PUBLIC_HOST" 2>/dev/null)
SERVED_CERT=$(printf '%s' "$SERVED_CERT_TEXT" | openssl x509 -noout -subject -issuer -dates -ext subjectAltName 2>&1)
SERVED_PUB=$(printf '%s' "$SERVED_CERT_TEXT" | openssl x509 -noout -pubkey 2>/dev/null | openssl sha256 | awk '{print $NF}')
echo "$SERVED_CERT"
echo "served pubkey sha256: $SERVED_PUB"
echo

# Compare served cert to cert on disk (via SSH, if we can read it)
DISK_PUB=$(ssh $SSH_OPTS "${RUNNER_USER}@${SERVER_IP}" "openssl x509 -in $CERT_DIR/origin.pem -noout -pubkey 2>/dev/null | openssl sha256 | awk '{print \$NF}'" 2>/dev/null)
echo "on-disk pubkey sha256:  $DISK_PUB"
echo
if [ -z "$SERVED_PUB" ] || [ -z "$DISK_PUB" ]; then
  echo "INCONCLUSIVE - could not extract one or both public keys"
elif [ "$SERVED_PUB" = "$DISK_PUB" ]; then
  echo "MATCH - Traefik is serving the cert from $CERT_DIR/origin.pem"
else
  echo "MISMATCH - Traefik is serving a DIFFERENT cert than $CERT_DIR/origin.pem"
  echo "  This is the most common cause of a 526 with a correct-looking cert+key pair:"
  echo "  the cert+key on disk are valid and matching, but Traefik isn't loading them"
  echo "  (file provider not seeing the file, top-level tls.certificates not"
  echo "  pointing to the cert files, or Traefik hasn't reloaded since the cert was placed)."
  echo
  echo "  Common fixes:"
  echo "    1. Confirm the rendered instance yml's top-level tls: block points to the right files"
  echo "       (see section 8a/8b above)."
  echo "    2. Check what the Traefik file provider can see (section 7b above)."
  echo "    3. Force Traefik to reload: docker restart $CONTAINER_NAME"
  echo "       (or docker compose up -d $CONTAINER_NAME to pick up command-line changes)"
  echo "    4. Check $CONTAINER_NAME logs for provider errors (see section 7)."
fi

hr "Diagnostic complete"
