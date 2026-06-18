# GitHub Actions + GCP Workload Identity Federation Setup

This guide sets up GitHub Actions to deploy to Cloud Run using Workload Identity Federation (WIF) — no long-lived service account keys required.

---

## ⚠️ Why This Is a Manual Script (Not Automated)

WIF requires GCP credentials to set up, but those credentials can't come from WIF itself — that's the chicken-and-egg problem. Automating WIF setup would require a pre-existing GCP service account with `roles/iam.admin`, which is a long-lived credential and defeats the purpose of WIF.

**The tradeoff:** You run this script once (or after a disaster). After that, all subsequent authentication happens via WIF with no long-lived credentials needed.

See [Self-healing bindings](#self-healing-bindings) for how the setup is kept stable after the initial run.

---

## Repo access modes

Choose one in Step 1:

| Mode | When to use | attribute-condition |
|------|-------------|---------------------|
| **Option A** (single repo) | Recommended for prod | `attribute.repository=='your-org/your-repo'` |
| **Option B** (org-wide) | Dev/staging with trusted repos | `attribute.repository_owner=="your-org"` |
| **Option C** (specific repos) | Multiple repos, controlled access | `attribute.repository in ['repo-a', 'repo-b', ...]` |

For prod, use **Option A**. For dev/staging where you want quick multi-repo setup, use **Option B**. For teams that need multi-repo access without org-wide, use **Option C**.

---

## Overview

The setup has two parts:

| Who | Does what |
|-----|-----------|
| **Human (one-time)** | Creates GCP resources: SA, WIF pool, WIF provider, bindings |
| **GitHub Actions (every deploy)** | Authenticates via WIF, re-applies bindings (self-healing), runs terraform |

The WIF → SA bindings are set by **both** the human during setup **and** by GitHub Actions on every deploy. The GitHub Actions step self-heals: if bindings are ever deleted, the next deploy restores them.

---

## Prerequisites

- `gcloud` CLI installed and authenticated (`gcloud auth login`)
- Sufficient IAM permissions: roles/owner or roles/iam.admin + roles/resourcemanager.projectCreator
- GitHub repository

### Pre-flight checks

The setup script (Step 0) automatically verifies:
- gcloud version >= 450 (required for `create-oidc`)
- All required GCP APIs are enabled

If any API is disabled, the script prints the exact `gcloud services enable` command to fix it.

---

## One-time setup (steps 1–6)

Copy and run the snippet below in one block. **Edit the variables in Step 1 first** to match your project.

All errors are collected and printed at the end — the script is idempotent by nature (re-running a create that already exists will succeed without error).

```bash
# ─────────────────────────────────────────────────────────────────────────────
# SETUP SCRIPT — WIF for GitHub Actions
# Run once per project.
# STEP 1 (variables) → STEP 0 (pre-flight) → STEP 2-6 (setup)
# ─────────────────────────────────────────────────────────────────────────────
ERRORS=()
CMD_LOG="/tmp/wif_setup_cmds.sh"
> "$CMD_LOG"

# Helper: run a command, capture its exit code, log it
# Idempotent: treats "already exists" / CONFLICT errors as success (already set up).
run() {
  local label="$1"; shift
  local cmd="$*"
  local output; output=$("$@" 2>&1)
  local rc=$?
  echo "[$label] $cmd" >> "$CMD_LOG"
  echo "$output" >> "$CMD_LOG"
  if   [[ $rc -eq 0 ]]; then
    echo "  ✓ $label"
  elif echo "$output" | grep -qEi "CONFLICT|ALREADY EXISTS|subject of a conflict|RESOURCE_ALREADY_EXISTS"; then
    echo "  ✓ $label (already done)"
  else
    echo "  ✗ FAILED: $label (exit $rc)"
    ERRORS+=("$label: exit $rc — see $CMD_LOG")
  fi
  return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# STEP 1 — Configure your project values
# Edit these values before running. Everything else references them.
# ─────────────────────────────────────────────────────────────────────────────
export PROJECT_ID="globalbiting-dev"              # GCP project ID
export POOL_NAME="github-pool"                  # WIF pool identifier
export PROVIDER_NAME="github-provider-daroja"   # WIF provider identifier
export SA_NAME="github-actions-deploy"          # Deploy service account name
export REGION="us-central1"                     # GCP region for resources
export github_org="DarojaAI"                   # GitHub organization slug

# REPO ACCESS MODE — choose one:
# OPTION A — Single repo (strictest, recommended for prod)
# export GITHUB_REPOS="your-org/your-repo"
# OPTION B — All repos in your org (less restrictive, good for dev/staging)
export GITHUB_REPOS=""
# OPTION C — Multiple specific repos (space-separated)
# export GITHUB_REPOS="your-org/repo-a your-org/repo-b"

# ─────────────────────────────────────────────────────────────────────────────
# STEP 0 — Pre-flight checks
# ─────────────────────────────────────────────────────────────────────────────
echo "=== Pre-flight checks ==="

# Validate that required variables have been configured (not left as placeholders)
if [[ "$PROJECT_ID" == "your-gcp-project-id" ]]; then
  echo "  ✗ PROJECT_ID is still set to the placeholder value."
  echo "    Edit STEP 1 and set PROJECT_ID to your actual GCP project ID (e.g. globalbiting-dev)."
  ERRORS+=("PROJECT_ID is a placeholder — must be edited before running")
fi

if [[ "$github_org" == "your-org" ]]; then
  echo "  ✗ github_org is still set to the placeholder value."
  echo "    Edit STEP 1 and set github_org to your GitHub organization slug (e.g. DarojaAI)."
  ERRORS+=("github_org is a placeholder — must be edited before running")
fi

if [[ ${#ERRORS[@]} -gt 0 ]]; then
  echo ""
  echo "=== Pre-flight FAILED — fix above and re-run ==="
  echo ""
  echo "Press Enter to exit..."
  read
  exit 1
fi

# Check gcloud version (minimum 450 for create-oidc)
MIN_GCLOUD_VERSION=450
GCLOUD_VERSION=$(gcloud version 2>/dev/null | grep -oE '[0-9]+' | head -1)
if [[ -z "$GCLOUD_VERSION" ]] || [[ "$GCLOUD_VERSION" -lt "$MIN_GCLOUD_VERSION" ]]; then
  echo "  ✗ gcloud version too old: $GCLOUD_VERSION (need >= $MIN_GCLOUD_VERSION for create-oidc)"
  echo "    Run: gcloud components update"
  ERRORS+=("gcloud version too old: $GCLOUD_VERSION < $MIN_GCLOUD_VERSION")
else
  echo "  ✓ gcloud version: $GCLOUD_VERSION"
fi

# Check required GCP APIs are enabled
REQUIRED_APIS=(
  "iam.googleapis.com"
  "cloudresourcemanager.googleapis.com"
  "artifactregistry.googleapis.com"
  "run.googleapis.com"
  "cloudbuild.googleapis.com"
  "secretmanager.googleapis.com"
  "compute.googleapis.com"
  "storage.googleapis.com"
  "apphub.googleapis.com"
)

DISABLED_APIS=()
# Check each required API by grepping the enabled list for the project.
ENABLED_APIS=$(gcloud services list --enabled \
  --project="$PROJECT_ID" 2>/dev/null)
for api in "${REQUIRED_APIS[@]}"; do
  if echo "$ENABLED_APIS" | grep -qw "$api"; then
    echo "  ✓ API enabled: $api"
  else
    echo "  ✗ API disabled: $api"
    DISABLED_APIS+=("$api")
  fi
done

if [[ ${#DISABLED_APIS[@]} -gt 0 ]]; then
  echo ""
  echo "  ✗ ${#DISABLED_APIS[@]} disabled API(s). Enable with:"
  echo "    gcloud services enable ${DISABLED_APIS[*]}"
  ERRORS+=("${#DISABLED_APIS[@]} disabled API(s): ${DISABLED_APIS[*]}")
fi

if [[ ${#ERRORS[@]} -gt 0 ]]; then
  echo ""
  echo "=== Pre-flight FAILED — fix above and re-run ==="
  echo ""
  echo "Press Enter to exit..."
  read
  exit 1
fi

echo "  ✓ All pre-flight checks passed"
echo ""

# ─────────────────────────────────────────────────────────────────────────────
# STEP 2 — Create the deploy service account
# ─────────────────────────────────────────────────────────────────────────────
run "Create SA" gcloud iam service-accounts create "$SA_NAME" \
  --project="$PROJECT_ID" --display-name="GitHub Actions Deploy"
export SA_EMAIL="${SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"

# ─────────────────────────────────────────────────────────────────────────────
# STEP 3 — Grant roles to the deploy SA
# ─────────────────────────────────────────────────────────────────────────────
run "Grant Cloud Build builder" gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/cloudbuild.builds.builder" --condition=None

run "Grant Cloud Run admin" gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/run.admin" --condition=None

run "Grant Security Admin (for modifying service account IAM bindings)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/iam.securityAdmin" --condition=None

# The Artifact Registry step was removed from this script.
# Each project should create its Artifact Registry repository in Terraform instead.
# See: terraform/main.tf - google_artifacts_repository resource

run "Grant Secret Manager admin" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/secretmanager.admin" --condition=None

# Required for Terraform's google_artifact_registry_repository_iam_member resource
# The SA needs artifactregistry.admin (not just writer) because Terraform uses
# setIamPolicy which requires admin-level permissions on the repository.
run "Grant Artifact Registry admin (for Terraform IAM member)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/artifactregistry.admin" --condition=None

# ────────────────────────────────────────────────────────────────────────────
# Cross-AR consumer reader (Pattern 1, optional)
# ────────────────────────────────────────────────────────────────────────────
# Only required if this SA is going to `FROM` a prebuilt base image published
# by ANOTHER repository's CI in a shared Artifact Registry. The canonical
# example is consumers (dev-nexus, rag_research_tool, ...) pulling the
# `vpc-runner-base` image published by the devnexus-common release pipeline at
# `us-central1-docker.pkg.dev/${PROJECT_ID}/devnexus-common/vpc-runner-base:*`.
#
# Reference: devnexus-common/docker/vpc-runner/README.md "Pattern 1 — FROM a
# prebuilt base image (best)". The `artifactregistry.admin` grant above
# already covers read in the SAME project, so this section is only needed when
# the base image lives in a DIFFERENT project (or when you want to apply
# least-privilege to a single repo even within the same project).
#
# Defaults match the current single-project layout. Override
# CONSUMER_AR_REPO_REGION, CONSUMER_AR_REPO_PROJECT, or CONSUMER_AR_REPO_NAME
# before invoking this script if you are cross-project consuming. Set
# SKIP_CROSS_AR_READER=1 to skip the block entirely.
# ────────────────────────────────────────────────────────────────────────────
if [[ -z "${SKIP_CROSS_AR_READER:-}" ]]; then
  : "${CONSUMER_AR_REPO_REGION:=${REGION}}"
  : "${CONSUMER_AR_REPO_PROJECT:=${PROJECT_ID}}"
  : "${CONSUMER_AR_REPO_NAME:=devnexus-common}"
  # Probe whether the target AR repo exists. Treat "not found" as a
  # forward-compatible no-op: the repo is created by the publisher
  # pipeline (e.g. devnexus-common's publish-vpc-runner-base.yml) the
  # first time it runs, which may be AFTER this script. The grant will
  # be picked up automatically on the next WIF setup run after the
  # publisher has created the repo. Other gcloud errors (auth, API
  # disabled, etc.) still bubble up via the `run` helper.
  if gcloud artifacts repositories describe "${CONSUMER_AR_REPO_NAME}" \
       --project="${CONSUMER_AR_REPO_PROJECT}" \
       --location="${CONSUMER_AR_REPO_REGION}" \
       --format='value(name)' >/dev/null 2>&1; then
    # Idempotent: add-iam-policy-binding is a no-op when the binding exists.
    run "Grant AR reader on ${CONSUMER_AR_REPO_PROJECT}/${CONSUMER_AR_REPO_NAME} (for cross-AR consumers)" \
      gcloud artifacts repositories add-iam-policy-binding "${CONSUMER_AR_REPO_NAME}" \
        --project="${CONSUMER_AR_REPO_PROJECT}" \
        --location="${CONSUMER_AR_REPO_REGION}" \
        --member="serviceAccount:${SA_EMAIL}" \
        --role="roles/artifactregistry.reader" --condition=None
  else
    echo "  -- ${CONSUMER_AR_REPO_PROJECT}/${CONSUMER_AR_REPO_NAME}: AR repo not yet provisioned; skipping (will run after the publisher pipeline first executes)"
  fi
fi

run "Grant Storage Admin (for terraform destroy of GCS buckets)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/storage.admin" --condition=None

run "Grant Storage Object Admin (for terraform state buckets)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/storage.objectAdmin" --condition=None

# Required so terraform plan can read project resources during refresh.
# Without these, terraform plan fails with 403 errors on compute, storage, and service APIs.
run "Grant Project IAM Admin (for all getIamPolicy reads during plan/apply)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/resourcemanager.projectIamAdmin" --condition=None

run "Grant Service Usage Admin (for listing enabled APIs during plan)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/serviceusage.serviceUsageAdmin" --condition=None

run "Grant Compute Viewer (for reading compute resources during plan)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/compute.viewer" --condition=None

# Required for terraform apply to create/update firewall rules and network policies.
# roles/compute.viewer is read-only and does NOT include compute.firewalls.update.
run "Grant Compute Network Admin (for firewall and network updates during apply)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/compute.networkAdmin" --condition=None

# Required for compute instance creation, disk creation, firewall updates, and all other
# compute write operations during terraform apply. compute.networkAdmin only covers networks
# and firewall list/get; it does NOT include instance creation, disk creation, or firewall update.
# compute.admin provides full compute access. Alternatively, individual roles can be granted
# (roles/compute.instanceAdmin, roles/compute.storageAdmin, roles/compute.securityAdmin).
run "Grant Compute Admin (all compute write operations: instances, disks, firewalls)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/compute.admin" --condition=None

run "Grant Storage Object Viewer (for reading bucket IAM during plan)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/storage.objectViewer" --condition=None

run "Grant VPC Access Admin (for reading VPC connector during plan)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/vpcaccess.admin" --condition=None

# Required for terraform to create and manage monitoring uptime checks, alerts, and dashboards.
run "Grant Monitoring Editor (for uptime checks, alerts, and dashboards)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/monitoring.editor" --condition=None
run "Grant App Hub Admin (for App Hub application resources)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/apphub.admin" --condition=None

# Required so the SA can manage its own IAM bindings (self-healing on every deploy).
# Without this, the GitHub Actions workflow cannot add bindings to github-actions-deploy SA
# when running under WIF (which authenticates AS the SA, not as a separate admin).
run "Grant Service Account Admin (for self IAM management)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/iam.serviceAccountAdmin" --condition=None

# Required so the SA can act as other service accounts when creating compute instances.
# Without this, terraform cannot attach a service account to a VM (iam.serviceAccountUser).
run "Grant Service Account User (for attaching SA to postgres VM)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/iam.serviceAccountUser" --condition=None

# Required for terraform to read WIF pool/provider state during plan/apply.
# workloadIdentityUser does NOT grant iam.workloadIdentityPools.get permissions.
run "Grant WIF Pool Admin (for terraform plan/apply reads)"   gcloud projects add-iam-policy-binding "$PROJECT_ID"   --member="serviceAccount:${SA_EMAIL}"   --role="roles/iam.workloadIdentityPoolAdmin" --condition=None

# --- NEW PERMISSIONS FOR ALTERNATIVE A (Dynamic Firewall Management) ---

# Required to create, delete, and update firewall rules
run "Grant Compute Security Admin (for dynamic firewall rules)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/compute.securityAdmin" --condition=None

# Required to list and view network details to ensure rules apply to dev-nexus-network
run "Grant Compute Network Viewer (for network visibility)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/compute.networkViewer" --condition=None
# Required for terraform to create and manage Cloud Run services and jobs.
run "Grant Cloud Run Admin (for Cloud Run services and jobs)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/run.admin" --condition=None

# Required for terraform to create and manage Artifact Registry repositories.
run "Grant Artifact Registry Admin (for Docker repositories)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/artifactregistry.admin" --condition=None

# Required for terraform to create and manage Secret Manager secrets.
run "Grant Secret Manager Admin (for secrets)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/secretmanager.admin" --condition=None

# Required for terraform to create and manage Cloud SQL / AlloyDB resources.
run "Grant Cloud SQL Admin (for database instances)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/cloudsql.admin" --condition=None

# Required for terraform to create Cloud Build triggers.
run "Grant Cloud Build Editor (for build triggers)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/cloudbuild.builds.editor" --condition=None

# Required for terraform to create and manage network connectivity tests.
run "Grant Network Management Admin (for connectivity tests)" \
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/networkmanagement.admin" --condition=None

# -----------------------------------------------------------------------


# ─────────────────────────────────────────────────────────────────────────────
# STEP 4 — Create or restore the WIF pool
# ─────────────────────────────────────────────────────────────────────────────
# Check if pool exists and is in DELETED state - need to undelete instead of create
POOL_STATE=$(gcloud iam workload-identity-pools describe "$POOL_NAME" \
  --location=global --project="$PROJECT_ID" \
  --format="value(state)" 2>/dev/null || echo "NOT_FOUND")

if [[ "$POOL_STATE" == "DELETED" ]]; then
  run "Undelete WIF pool (soft-deleted)" \
    gcloud iam workload-identity-pools undelete "$POOL_NAME" \
      --location=global --project="$PROJECT_ID"
elif [[ "$POOL_STATE" == "ACTIVE" ]]; then
  echo "  ✓ WIF pool (already active)"
else
  run "Create WIF pool" gcloud iam workload-identity-pools create "$POOL_NAME" \
    --project="$PROJECT_ID" --location=global --display-name="GitHub Actions Pool"
fi

# ─────────────────────────────────────────────────────────────────────────────
# STEP 5 — Create the WIF GitHub provider
# ─────────────────────────────────────────────────────────────────────────────
ATTR_COND=""
ATTR_MAPPING="google.subject=assertion.sub"
if [[ -n "$GITHUB_REPOS" ]]; then
  # Option A/C: repo-specific
  ATTR_MAPPING+=",attribute.repository=assertion.repository"
  if [[ "$GITHUB_REPOS" == *" "* ]]; then
    IN_CLAUSE="${GITHUB_REPOS// /', '}"
    ATTR_COND="attribute.repository in ['${IN_CLAUSE}']"
  else
    ATTR_COND="attribute.repository=='${GITHUB_REPOS}'"
  fi
else
  # Option B (org-wide): use repository_owner attribute
  ATTR_MAPPING+=",attribute.repository=assertion.repository,attribute.repository_owner=assertion.repository_owner"
  ATTR_COND="attribute.repository_owner==\"${github_org}\""
fi

# Check if provider exists and is in DELETED state - need to undelete instead of create
PROVIDER_STATE=$(gcloud iam workload-identity-pools providers describe "$PROVIDER_NAME" \
  --location=global --workload-identity-pool="$POOL_NAME" --project="$PROJECT_ID" \
  --format="value(state)" 2>/dev/null || echo "NOT_FOUND")

if [[ "$PROVIDER_STATE" == "DELETED" ]]; then
  run "Undelete WIF provider (soft-deleted)" \
    gcloud iam workload-identity-pools providers undelete "$PROVIDER_NAME" \
      --location=global --workload-identity-pool="$POOL_NAME" --project="$PROJECT_ID"
elif [[ "$PROVIDER_STATE" == "ACTIVE" ]]; then
  echo "  ✓ WIF provider (already active)"
else
  run "Create WIF provider (create-oidc)" \
    gcloud iam workload-identity-pools providers create-oidc "$PROVIDER_NAME" \
      --project="$PROJECT_ID" --location=global \
      --workload-identity-pool="$POOL_NAME" --display-name="GitHub Provider" \
      --issuer-uri="https://token.actions.githubusercontent.com" \
      --attribute-mapping="$ATTR_MAPPING" \
      ${ATTR_COND:+--attribute-condition="$ATTR_COND"}
fi

# ─────────────────────────────────────────────────────────────────────────────
# STEP 6 — Bind the WIF pool to the deploy SA
# ─────────────────────────────────────────────────────────────────────────────
export PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" \
  --format='value(projectNumber)')"
export POOL="projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL_NAME}"
export PROVIDER="${POOL}/providers/${PROVIDER_NAME}"

# Note: $POOL includes the projects/... prefix for gcloud resource paths.
# For IAM member identifiers in add-iam-policy-binding, use POOL_ID only:
#   principalSet://iam.googleapis.com/locations/global/workloadIdentityPools/${POOL_NAME}

if [[ -z "$GITHUB_REPOS" ]]; then
  # Option B: org-wide — binds ALL repos in the org via attribute.repository_owner
  echo "  Mode: organization-wide: $github_org"
  MEMBER="principalSet://iam.googleapis.com/${POOL}/attribute.repository_owner/${github_org}"
  run "Org binding (${github_org}): workloadIdentityUser" \
    gcloud iam service-accounts add-iam-policy-binding "$SA_EMAIL" \
      --project="$PROJECT_ID" --role="roles/iam.workloadIdentityUser" \
      --member="$MEMBER"
  run "Org binding (${github_org}): serviceAccountTokenCreator" \
    gcloud iam service-accounts add-iam-policy-binding "$SA_EMAIL" \
      --project="$PROJECT_ID" --role="roles/iam.serviceAccountTokenCreator" \
      --member="$MEMBER"
else
  # Option A/C: repo-specific — attribute-based (principalSet://)
  echo "  Mode: repo-specific: $GITHUB_REPOS"
  for REPO in $GITHUB_REPOS; do
    MEMBER="principalSet://iam.googleapis.com/${POOL}/attribute.repository/${REPO}"
    run "Repo binding ($REPO): workloadIdentityUser" \
      gcloud iam service-accounts add-iam-policy-binding "$SA_EMAIL" \
        --project="$PROJECT_ID" --role="roles/iam.workloadIdentityUser" \
        --member="$MEMBER"
    run "Repo binding ($REPO): serviceAccountTokenCreator" \
      gcloud iam service-accounts add-iam-policy-binding "$SA_EMAIL" \
        --project="$PROJECT_ID" --role="roles/iam.serviceAccountTokenCreator" \
        --member="$MEMBER"
  done
fi

# ─────────────────────────────────────────────────────────────────────────────
# SUMMARY
# ─────────────────────────────────────────────────────────────────────────────
echo ""
if [[ ${#ERRORS[@]} -eq 0 ]]; then
  echo "=== ✅ SUCCESS ==="
  echo "WIF_PROVIDER:        $PROVIDER"
  echo "WIF_SERVICE_ACCOUNT: $SA_EMAIL"
  echo ""
  echo "Add these two variables in GitHub → Settings → Actions → Variables"
else
  echo "=== ❌ FAILED (${#ERRORS[@]} step(s)) ==="
  for err in "${ERRORS[@]}"; do
    echo "  • $err"
  done
  echo ""
  echo "Full command log: $CMD_LOG"
  echo ""
  echo "Press Enter to exit..."
  read
fi
```

---

## Step 7 — Add GitHub Variables

Run the script above. It prints the two values you need at the end. In GitHub → **Settings** → **Actions** → **Variables** → **New variable**, add:

| Variable | Value (from script output) |
|----------|----------------------------|
| `WIF_PROVIDER` | `projects/<NUMBER>/locations/global/workloadIdentityPools/github-pool/providers/github-provider-daroja` |
| `WIF_SERVICE_ACCOUNT` | `github-actions-deploy@<PROJECT_ID>.iam.gserviceaccount.com` |

Use **Variables** (not Secrets) — these are identifiers, not credentials.

## Step 8 — Set up GitHub Environments (for Terraform)

For multi-environment Terraform deploys (dev/staging/prod), see [docs/guides/MULTI_ENV_SETUP.md](https://github.com/DarojaAI/dev-nexus/blob/main/docs/standards/MULTI_ENV_SETUP.md).

Each environment needs:
- **Variables**: `TF_VAR_project_id`, `TF_VAR_secret_prefix`, `TF_VAR_frontend_url`, etc.
- **Secrets**: `PROD_GITHUB_TOKEN`, `PROD_ANTHROPIC_API_KEY`, `PROD_POSTGRES_PASSWORD`, etc.

Terraform reads from `TF_VAR_*` env vars at CI time. No secrets in tfvars files.

## Step 9 — Add service account key to relevant environment variables in Github

copy the JSON version of service account key in GCP_SA_KEY


---

## Next Steps — Running Your First Deploy

After the setup script completes successfully, trigger the Terraform workflow from GitHub Actions:

**→ Go to: GitHub → Actions → "Terraform Apply" → Run workflow**

- Select environment: **`prod`**
- Leave `wif_only` unchecked (default = **false**)
- Leave `target` empty

The workflow will:

1. Authenticate via WIF — validates the setup works end-to-end
2. Re-apply WIF bindings — these already exist from the setup script, this is a no-op
3. **Import WIF resources into terraform state** — tells terraform the pool and provider already exist (so it won't try to re-create them)
4. Run `terraform plan` and `terraform apply` — provisions all other GCP infrastructure (secrets, Cloud Run, postgres, networking)

Use `wif_only: true` **only** if a full apply fails with 409 conflicts on WIF resources and you just need to apply non-WIF changes. In normal operation, always run with `wif_only: false` (the default).

---

## How the deploy works

Every GitHub Actions run does this:

```
1. Authenticate via WIF
   → WIF provider → impersonates github-actions-deploy SA

2. Configure WIF SA bindings (self-healing step)
   → Re-applies the two gcloud bindings from Step 6
   → Idempotent: re-applying a binding that already exists is a no-op

3. Terraform apply
   → Manages all other GCP resources

4. Deploy to Cloud Run
   → Build, push, deploy
```

The self-healing step (step 2) means the bindings are never accidentally broken by a manual deletion or a misconfigured terraform state. Every deploy confirms they're in place.

### ⚠️ Terraform destroy does not remove WIF bindings

Running `terraform destroy` will delete the WIF pool and provider, but **the IAM bindings (workloadIdentityUser, serviceAccountTokenCreator) are managed by `gcloud` commands in the workflow, not by terraform**. They are not tracked in terraform state and will remain in GCP after a destroy.

To fully clean up WIF bindings manually after a destroy:

```bash
export PROJECT_ID="your-gcp-project-id"
export SA_EMAIL="github-actions-deploy@${PROJECT_ID}.iam.gserviceaccount.com"
export PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')"
export POOL="projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/github-pool"

gcloud iam service-accounts remove-iam-policy-binding "$SA_EMAIL" \
  --project="$PROJECT_ID" \
  --role="roles/iam.workloadIdentityUser" \
  --member="principalSet://iam.googleapis.com/${POOL}/attribute.repository_owner/your-org"

gcloud iam service-accounts remove-iam-policy-binding "$SA_EMAIL" \
  --project="$PROJECT_ID" \
  --role="roles/iam.serviceAccountTokenCreator" \
  --member="principalSet://iam.googleapis.com/${POOL}/attribute.repository_owner/your-org"
```

---

## Verification

Trigger a workflow dispatch. It should complete without auth errors.

---

## Troubleshooting

**`Permission 'iam.serviceAccounts.getAccessToken' denied`**

The `serviceAccountTokenCreator` binding is missing. Re-run the binding step — use org-wide format if you used Option B during setup:

```bash
export PROJECT_ID="your-gcp-project-id"     # e.g. globalbiting-dev
export POOL_NAME="github-pool"
export SA_NAME="github-actions-deploy"
export github_org="your-org"                # e.g. DarojaAI — same value as in Step 1
export SA_EMAIL="${SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"
export PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')"
export POOL="projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL_NAME}"

# Option B (org-wide) — if github_org is set and GITHUB_REPOS is empty:
gcloud iam service-accounts add-iam-policy-binding "$SA_EMAIL" \
  --project="$PROJECT_ID" \
  --role="roles/iam.serviceAccountTokenCreator" \
  --member="principalSet://iam.googleapis.com/${POOL}/attribute.repository_owner/${github_org}"

# Option A/C (repo-specific) — if GITHUB_REPOS is set instead:
# for REPO in $GITHUB_REPOS; do
#   gcloud iam service-accounts add-iam-policy-binding "$SA_EMAIL" \
#     --project="$PROJECT_ID" \
#     --role="roles/iam.serviceAccountTokenCreator" \
#     --member="principalSet://iam.googleapis.com/${POOL}/attribute.repository/${REPO}"
# done
```

**`gcloud builds submit` fails with auth error**

The WIF provider's attribute condition may not match. Check it:

```bash
export PROJECT_ID="your-gcp-project-id"
export POOL_NAME="github-pool"
export PROVIDER_NAME="github-provider-daroja"

gcloud iam workload-identity-pools providers describe "$PROVIDER_NAME" \
  --project="$PROJECT_ID" \
  --location=global \
  --workload-identity-pool="$POOL_NAME"
```

Ensure `attributeCondition` includes `attribute.repository=="your-org/your-repo"`.

trigger
