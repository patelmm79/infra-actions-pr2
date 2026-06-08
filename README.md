# DarojaAI Infra Actions

Shared composite action library for all DarojaAI CI/CD workflows. Designed for GCP, Docker, Terraform, and cross-cutting responsibilities.

## Vision

- **Composite actions over reusable workflows**: Each action is a self-contained unit of work that callsites compose explicitly.
- **Parameterised by default**: No project-specific identifiers baked in. Every environment-specific value is an input.
- **Idempotent & fast-fail**: Actions are safe to rerun. On failure they exit early with a clear error string.
- **Inline shell only**: No external script files to version and sync. Everything lives inside `action.yml`.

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
- All mechanisms degrade gracefully: with empty `retry_on` and `phase_1_targets`, the action is a thin wrapper.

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