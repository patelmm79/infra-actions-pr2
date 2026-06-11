# GitHub Actions Deployment Pattern

**⚠️ See `INFRASTRUCTURE_CONFIGURATION.md` for the canonical reference.**

This document describes the deployment pattern used for Cloud Run services in dev-nexus.

## Quick Reference

All infrastructure configuration is managed via **12 canonical variables**. See `INFRASTRUCTURE_CONFIGURATION.md` for:
- The complete list of required variables
- How to set them in GitHub
- VPC architecture (PostgreSQL on private VPC + Cloud Run)
- Terraform + dbt integration
- Validation checklist

## Architecture

```
GitHub Push → GitHub Actions → Artifact Registry → Cloud Run (private VPC)
                   ↓                                       ↓
            Contract validation                    PostgreSQL (private)
            Run tests                              via VPC Connector
            Build image                                     ↑
            Deploy to Cloud Run                   (terraform manages all)
            Smoke tests
```

## Components

### 1. GitHub Actions Workflow (`.github/workflows/deploy-production.yml`)

The workflow handles:
- **Contract validation** (early check for missing variables)
- Building the Docker image
- Pushing to Artifact Registry
- Deploying to Cloud Run (with private VPC connectivity)
- Running dbt validation
- Running smoke tests

Key features:
- Uses **Workload Identity Federation (WIF)** for GCP auth (`GCP_WIF_PROVIDER`, `GCP_WIF_SERVICE_ACCOUNT`)
- Runs contract validation before proceeding
- Runs tests before deployment
- Deploys to specific revision
- Runs health checks after deployment
- Sends notifications on completion (Discord)
- Creates GitHub deployment record

### 2. Terraform (`terraform/main.tf`)

Defines:
- **VPC infrastructure** (via vpc-infra module, version pinned)
- Cloud Run service with private VPC connectivity
- Cloud SQL connection pooling (via VPC connector)
- Secrets via Secret Manager
- IAM bindings
- All resource names include `${environment}` suffix

**All Terraform variables derive from the 12 canonical variables** — no additional config needed.

### 3. Artifact Registry

- Registry: `us-central1-docker.pkg.dev/{GCP_PROJECT_ID}/dev-nexus/`
- Image: `{service-name}:latest`

### 4. VPC Architecture

**Private VPC setup**:
- PostgreSQL: No public IP, private VPC only
- Cloud Run: Private VPC connectivity to PostgreSQL
- GitHub Actions: Access via VPC Access Connector (tunnel)

See `INFRASTRUCTURE_CONFIGURATION.md` for detailed architecture diagram and configuration.

## Workflow Triggers

- **Push to main**: Full CI/CD pipeline (with path filters)
- **workflow_dispatch**: Manual deployment with environment selection
- **Contract validation**: Runs on every workflow execution

## Key Differences from Cloud Build Auto-Deploy

| Aspect | GitHub Actions | Cloud Build |
|--------|---|---|
| Tests | Runs before deploy | Not built-in |
| Control | Full control over deploy | Auto-deploys on image push |
| Notifications | Discord, GitHub deployments | Limited |
| Traffic | Can do gradual rollouts | All-or-nothing |
| Secrets | Managed via TF + workflow | Less control |
| **Data Contract** | **Validates consistency** | Not available |
| **VPC Support** | **Full private VPC access** | Limited |

## Environment Configuration

**Use ONLY the 12 canonical variables** — everything else is derived:

| Variable | Set in GitHub | Used by | Example |
|----------|---|---|---|
| `ENVIRONMENT` | Variables | All | `prod` |
| `GCP_PROJECT_ID` | Variables | Terraform | `globalbiting-dev` |
| `GCP_REGION` | Variables | Terraform | `us-central1` |
| `GCP_WIF_PROVIDER` | Variables | GitHub Actions auth | `projects/123/locations/global/.../github` |
| `GCP_WIF_SERVICE_ACCOUNT` | Variables | GitHub Actions auth | `github-actions@globalbiting-dev.iam...` |
| `BACKEND_URL` | Variables | Cloud Run env | `https://api.example.com` |
| `FRONTEND_URL` | Variables | Cloud Run env | `https://app.example.com` |
| `POSTGRES_HOST` | Variables | Cloud Run + dbt | `10.0.1.5` |
| `POSTGRES_PORT` | Variables | Cloud Run + dbt | `5432` |
| `POSTGRES_DB` | Variables | Cloud Run + dbt | `analytics` |
| `POSTGRES_USER` | Variables | Cloud Run + dbt | `app_user` |
| `POSTGRES_PASSWORD` | **Secrets** | Cloud Run + dbt | (secret) |

**Setup**: Repository Settings → Environments → Set these variables + secret

## Secrets (via GitHub)

- `POSTGRES_PASSWORD`: PostgreSQL password (secret, not public variable)
- (Optional) `DISCORD_WEBHOOK_URL`: For notifications
- (Optional) `GCP_CREDENTIALS`: Backup for GCP auth if WIF unavailable
