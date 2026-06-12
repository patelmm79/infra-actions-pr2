# DarojaAI Infra Actions

Shared composite action library for all DarojaAI CI/CD workflows. Designed for GCP, Docker, Terraform, and cross-cutting responsibilities.

## Vision

- **Composite actions over reusable workflows**: Each action is a self-contained unit of work that callsites compose explicitly.
- **Parameterised by default**: No project-specific identifiers baked in. Every environment-specific value is an input.
- **Idempotent & fast-fail**: Actions are safe to rerun. On failure they exit early with a clear error string.
- **Inline shell preferred**: Most actions live entirely inside `action.yml`. The exception is `tool/terraform/import-manifest`, which bundles a small Python helper (`import.py`) because YAML/JSON parsing, variable expansion, and per-entry state checks are impractical as inline bash. The Python file is colocated with `action.yml` and made executable by the action itself.

## Directory Structure

```
.
├── LICENSE
├── README.md
├── CONTRIBUTING.md              # Composite action rules and authoring guide
├── .github/
│   └── workflows/
│       └── ci.yml               # YAML validation + lint
├── platform/
│   ├── gcp/                     # GCP-specific actions
│   └── hetzner/                 # Hetzner-specific actions
├── resilience/                   # Chaos / recovery actions
├── shared/                       # Cross-cutting utilities
└── tool/
    ├── docker/                   # Build, push, scan
    ├── performance/              # Load-test helpers
    └── terraform/                # Setup, validate, apply, scan
```

## Version Compatibility

| Component | Version | Notes |
|-----------|---------|-------|
| GitHub Actions Runner | `ubuntu-latest` | Required for composite actions |
| Google Cloud SDK | `>= 449.0.0` | `google-github-actions/setup-gcloud` |
| Terraform | `>= 1.7.0` | `hashicorp/setup-terraform` |
| Docker | `>= 24.0` | BuildKit enabled by default |
| Trivy | `>= 0.49.0` | `aquasecurity/trivy-action` |
| Checkov | `>= 3.0.0` | `bridgecrewio/checkov-action` |
| Node.js | `>= 20` | Semantic release runtime |
| Python | `>= 3.11` | Checkov / helper scripts |

## Action Contracts

This section documents cross-repo agreements: naming patterns, pin versions, and expected inputs for actions consumed by other repos.

### GCP Cloud Run Job Naming

All Cloud Run Jobs follow the pattern: `{REPO_NICKNAME}-{ENVIRONMENT}-{suffix}`

| Action | Expected job name | Notes |
|--------|------------------|-------|
| `atlas-migrate-via-job` | `{REPO}-{env}-vpc-runner` | Uses the VPC runner job; the suffix is `-vpc-runner`, **not** `-atlas-migrate` |
| `run-cloud-run-job` | Any valid Cloud Run Job name | Caller is responsible for the job existing |

Do not create a separate "atlas-migrate" job. The VPC runner job is a general-purpose runner; Atlas commands are passed as args at execution time.

### Consumer Repo Version Pinning

Consumer repos (`dev-nexus`, `rag-research-tool`, etc.) should pin to a specific release tag:

```yaml
# Preferred — pinned to a release
uses: DarojaAI/infra-actions/platform/gcp/atlas-migrate-via-job@v1.2.3

# Acceptable for development — latest on main
uses: DarojaAI/infra-actions/platform/gcp/atlas-migrate-via-job@main
```

Do not use `@sha` pins unless you have a specific reason. Tags are created by semantic-release on every merged commit.

### Pinning Terraform Module Versions

When `infra-actions` references Terraform modules (e.g. `terraform-gcp-wrappers`), consumer repos should pin to the corresponding module release tag. Module breaking changes are documented in module CHANGELOGs and announced in the infra-actions release notes.

## Terraform Apply Resilient

`tool/terraform/apply-resilient@main` wraps `terraform apply` with three opt-in resilience mechanisms that consumer repos otherwise wrap in custom bash `until` loops:

1. **Retry with exponential backoff** for known transient errors (GCP API eventual consistency, IAM propagation delays, rate limits).
2. **State lock detection and optional auto-release** for GCS, S3, and local backends.
3. **Two-phase apply** (`-target=` first, full apply second) with **best-effort rollback** of Phase 1 if Phase 2 fails.

All three are opt-in. With all defaults the action behaves like a thin wrapper over `terraform apply`.

### Inputs

| Name | Default | Description |
|------|---------|-------------|
| `terraform_dir` | (required) | Directory containing Terraform configuration. |
| `plan_file` | (required) | Path to the saved Terraform plan file. |
| `auto_approve` | `true` | Pass `-auto-approve` to `terraform apply`. |
| `lock` | `true` | Use state locking. |
| `retry_on` | (see below) | Comma-separated regex patterns to retry on. Empty disables retry. |
| `max_retries` | `3` | Max retry attempts (total attempts = `max_retries + 1`). |
| `backoff_base_seconds` | `5` | Initial backoff. Doubles each retry. `0` disables backoff. |
| `check_state_lock` | `true` | Run `terraform plan -lock` first to surface stale locks. |
| `auto_release_stale_lock` | `false` | If a stale lock is detected, run `terraform force-unlock`. **Use with care.** |
| `stale_lock_threshold_minutes` | `30` | Locks older than this many minutes are considered stale. |
| `lock_id` | (empty) | Optional specific lock ID to release. Empty = auto-detect. |
| `phase_1_targets` | (empty) | Comma-separated targets for Phase 1. Empty = single-phase apply. |
| `auto_rollback` | `false` | If Phase 2 fails, attempt to undo Phase 1 with `terraform destroy -target=...`. |

Default `retry_on` patterns: `subnet not found|resource not yet created|timeout|rateLimitExceeded|IAM|propagation|UNAVAILABLE|try again`.

### Outputs

| Name | Description |
|------|-------------|
| `apply_status` | `success`, `partial_success` (any retries), or `failure`. |
| `attempt_count` | Number of apply attempts (including retries). |
| `lock_released` | `true` if a stale state lock was released. |
| `rolled_back` | `true` if Phase 1 was rolled back after Phase 2 failure. |

### Example usage

Two-phase VPC-first pattern (used by dev-nexus):

```yaml
- name: Apply with VPC-first + rollback
  uses: DarojaAI/infra-actions/tool/terraform/apply-resilient@main
  with:
    terraform_dir: terraform
    plan_file: plan.tfplan
    phase_1_targets: module.vpc_egress
    auto_rollback: 'true'
    max_retries: '5'
    backoff_base_seconds: '10'
```

### Safety notes

- **`auto_release_stale_lock=true`** forcibly unlocks state, which can corrupt concurrent operations. Only enable this for fully-isolated CI runs.
- **`auto_rollback=true`** runs `terraform destroy` for the Phase 1 targets if Phase 2 fails. This is best-effort — a failed rollback requires manual intervention.
- All mechanisms degrade gracefully: with empty `retry_on` and `phase_1_targets`, th

## Terraform Import Manifest

`tool/terraform/import-manifest@main` imports pre-existing Terraform resources into state using a declarative manifest file (JSON or YAML) checked into the consuming repo. It replaces the brittle inline `terraform import` bash heredocs that several repos maintain independently.

### Why a manifest?

- **Reviewable**: Import mappings are explicit files, not inline shell.
- **Idempotent**: Safe to re-run; resources already in state are skipped automatically.
- **Shareable**: Common patterns (secrets, routers, Cloud Run services) can be templated and reused across repos.
- **Testable**: Manifest files can be validated in CI (schema check, variable completeness).

### Manifest schema

JSON (zero dependencies):

```json
{
  "imports": [
    {
      "resource": "google_secret_manager_secret.github_token",
      "id": "projects/{project_id}/secrets/{secret_prefix}-github-token",
      "condition": "import_if_exists",
      "variables": {
        "project_id": "$GCP_PROJECT",
        "secret_prefix": "$SECRET_PREFIX"
      }
    },
    {
      "resource": "module.vpc_egress.google_compute_router.main[0]",
      "id": "projects/{project_id}/regions/{region}/routers/{repo_nickname}-{env}-vpc-router",
      "variables": {
        "project_id": "$GCP_PROJECT",
        "region": "us-central1",
        "repo_nickname": "dev-nexus",
        "env": "prod"
      }
    }
  ]
}
```

YAML (PyYAML is auto-installed user-local on first run; convert to JSON for zero-dep runs):

```yaml
imports:
  - resource: google_secret_manager_secret.github_token
    id: "projects/{project_id}/secrets/{secret_prefix}-github-token"
    condition: import_if_exists
    variables:
      project_id: $GCP_PROJECT
      secret_prefix: $SECRET_PREFIX
```

### Variable expansion

The action does two passes:

1. `{var}` placeholders in `id` are replaced from the entry's `variables` dict.
2. Each value in `variables` is itself expanded against process env vars (`${ENV}` or `$ENV`).

This means manifest values can pull from CI env vars without hardcoding.

### Inputs

| Name | Required | Default | Description |
|------|----------|---------|-------------|
| `manifest_path` | yes | — | Path to the manifest file. JSON or YAML. Relative to repo root unless absolute. |
| `terraform_dir` | yes | — | Directory containing the Terraform configuration. |
| `var_file` | no | empty | Path to a Terraform var file. Empty to skip. |

### Outputs

| Name | Description |
|------|-------------|
| `imported` | Number of resources successfully imported. |
| `already_present` | Number skipped because they were already in state. |
| `failed` | Number that failed to import. |
| `status` | `success` or `failure`. |

### Example usage

```yaml
- name: Import pre-existing resources
  uses: DarojaAI/infra-actions/tool/terraform/import-manifest@main
  with:
    manifest_path: .github/terraform-imports.yml
    terraform_dir: terraform/envs/prod
    var_file: terraform/envs/prod/terraform.tfvars
```

### Exit behaviour

- Exit 0 — all entries handled (imported or already in state).
- Exit 1 — one or more imports failed; see the GitHub Actions log for which addresses failed and why.
- Exit 2 — manifest parse error or missing file.

The action never silently swallows failures. Failed addresses are listed in the run

## Example Usage

```yaml
name: Deploy to Production

on:
  push:
    branches: [main]

jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4

      - name: Authenticate to GCP
        uses: DarojaAI/infra-actions/platform/gcp/auth@main
        with:
          project_id: my-project-id
          workload_identity_provider: projects/123/locations/global/workloadIdentityPools/github-pool/providers/github-provider
          service_account: ci-cd@my-project-id.iam.gserviceaccount.com

      - name: Detect Environment
        uses: DarojaAI/infra-actions/shared/detect-environment@main
        id: env
        with:
          branch_name: ${{ github.ref_name }}

      - name: Setup Terraform
        uses: DarojaAI/infra-actions/tool/terraform/setup@main
        with:
          terraform_version: "1.7.0"
          backend_config: envs/${{ steps.env.outputs.environment }}/backend.tfvars

      - name: Validate Terraform
        uses: DarojaAI/infra-actions/tool/terraform/validate@main

      - name: Scan Terraform Security
        uses: DarojaAI/infra-actions/tool/terraform/scan-security@main

      - name: Build & Push Image
        uses: DarojaAI/infra-actions/tool/docker/build-push@main
        with:
          image: my-app
          tag: ${{ github.sha }}
          registry: us-central1-docker.pkg.dev/my-project-id/my-repo

      - name: Deploy to Cloud Run
        uses: DarojaAI/infra-actions/platform/gcp/deploy-cloud-run@main
        with:
          service: my-service
          image: us-central1-docker.pkg.dev/my-project-id/my-repo/my-app:${{ github.sha }}
          region: us-central1
```

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for composite action authoring rules, input constraints, and naming conventions.

## Releasing

This repository uses [semantic-release](https://semantic-release.gitbook.io/semantic-release/) for automated versioning. Commit messages must follow the [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/) spec:

- `feat:` – new action or capability
- `fix:` – bug fix in an action
- `docs:` – README or inline documentation
- `refactor:` – internal restructuring with no user-facing change
- `ci:` – CI workflow changes
- `test:` – validation or test additions

Releases are published via the `@semantic-release/github` plugin with automatic tag creation.

## License

MIT — see [LICENSE](LICENSE).
