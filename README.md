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
