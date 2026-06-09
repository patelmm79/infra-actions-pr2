# `tool/diagnose/tls-cert`

Read-only diagnostic for the origin TLS cert on a remote host. SSHes in, runs a 9-section report, prints it. Makes no state changes.

## When to use

Diagnosing **CDN origin-cert errors** (Cloudflare 526 "Invalid SSL certificate", Fastly 503, etc.) and similar TLS-on-origin questions **without needing interactive SSH to the host**:

- Is the cert file actually on the host?
- Is the cert valid (not expired, not self-signed)?
- Does the cert's SAN cover the public hostname?
- Is the private key on the host a valid pair for the cert?
- Is the reverse-proxy container actually seeing the cert files (bind mount working)?
- Is the reverse-proxy itself logging TLS errors?
- What does a direct origin:443 probe return, bypassing the CDN?

## What it reports

9 sections, each with a clear pass/fail/inconclusive line:

| # | Section | What it answers |
|---|---------|-----------------|
| 0 | Host OpenSSL version | Matters because `openssl pkey -modulus` was removed in 3.x |
| 1 | Cert files on host | File presence and perms |
| 2 | Cert subject/issuer/dates | Valid CF Origin CA cert, not expired |
| 3 | Cert SAN | Hostnames the cert actually covers |
| 4 | Private key validity | Well-formed PEM |
| 5 | Key/cert public-key match | The single most useful check — MISMATCH means wrong key or wrong cert generation |
| 6 | What the container sees | Bind mount working |
| 6b | First lines of cert inside the container | Confirms the cert content the proxy is actually serving |
| 7 | Last proxy log lines mentioning cert/tls/error | Surfaces mount / parse / handshake errors |
| 8 | Rendered instance yml TLS block | Optional — certFile/keyFile paths match what the proxy is configured to load |
| 9 | Direct origin:443 from the runner | Bypasses the CDN — what the CDN edge actually sees when it connects |

## Inputs

| Name | Required | Default | Description |
|------|----------|---------|-------------|
| `server_ip` | yes | — | Server to SSH into |
| `public_host` | yes | — | Hostname to verify SAN against + direct probe target |
| `ssh_private_key` | yes | — | SSH key for `runner_user@server_ip` |
| `runner_user` | no | `root` | SSH user |
| `cert_dir` | no | `/opt/twenty-crm/traefik/certs` | Host cert dir (must contain `origin.pem` and `origin.key`) |
| `container_name` | no | `traefik` | Reverse-proxy container name |
| `container_cert_path` | no | `/etc/traefik/certs` | Cert path inside the container |
| `instance_yml_path` | no | `''` | Host path to rendered proxy config; empty to skip section 8 |

## Example usage

### As a one-off diagnostic dispatch

```yaml
name: Cert Diagnostic

on:
  workflow_dispatch:
    inputs:
      environment:
        description: 'GitHub environment (e.g., darojaai)'
        required: true
        type: environment

jobs:
  cert-diagnostic:
    runs-on: ubuntu-latest
    environment: ${{ github.event.inputs.environment }}
    steps:
      - name: Resolve server IP from Hetzner
        id: resolve_ip
        env:
          HCLOUD_TOKEN: ${{ secrets.HETZNER_API_TOKEN }}
          SERVER_NAME: ${{ vars.SERVER_NAME }}
        run: |
          IP=$(hcloud server list -o json | jq -r '...')
          echo "server_ip=$IP" >> "$GITHUB_OUTPUT"

      - name: Diagnose origin TLS cert
        uses: DarojaAI/infra-actions/tool/diagnose/tls-cert@main
        with:
          server_ip: ${{ steps.resolve_ip.outputs.server_ip }}
          public_host: ${{ vars.PUBLIC_HOST }}
          ssh_private_key: ${{ secrets.SSH_PRIVATE_KEY }}
```

### As a deploy post-step

```yaml
- name: Diagnose origin TLS cert
  if: success()
  uses: DarojaAI/infra-actions/tool/diagnose/tls-cert@main
  with:
    server_ip: 178.105.222.254
    public_host: crm.example.com
    ssh_private_key: ${{ secrets.SSH_PRIVATE_KEY }}
```

## What it caught in the wild

When the DarojaAI `twentycrm-management` deploy hit a Cloudflare 526, the first version of this script used `openssl pkey -modulus` for the cert/key comparison. On Ubuntu 22.04 (OpenSSL 3.0.2), that command silently returns empty, so the script reported MISMATCH for every cert — even valid pairs. Section 5 now uses `openssl x509 -pubkey` and `openssl pkey -pubout` with SHA-256 comparison, which works on both OpenSSL 1.x and 3.x.

A later fix removed `-noout` from the `pkey -pubout` line, which had been suppressing the only output we wanted.

Section 6b originally used the host cert path inside the container, where the path doesn't exist; it now uses `container_cert_path` (default `/etc/traefik/certs`).

## Pinning

```yaml
# Preferred — pinned to a release
uses: DarojaAI/infra-actions/tool/diagnose/tls-cert@v1.0.0

# Acceptable for development — latest on main
uses: DarojaAI/infra-actions/tool/diagnose/tls-cert@main
```

## Limitations

- **Read-only.** Never modifies the host. The cert install / fix is the caller's responsibility.
- **Linux-only.** Uses `ssh`, `openssl`, `docker exec` — assumes a POSIX host with the Docker CLI available to the SSH user.
- **No automatic remediation.** This answers "what's wrong", not "fix it". A 526 diagnosis from this script usually points at a missing cert on the host, a cert/key mismatch, or a Cloudflare SSL mode misconfiguration — all of which need a separate fix.
