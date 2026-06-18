# Tested Versions Matrix

This is the canonical list of `DarojaAI/infra-actions` versions that have been
end-to-end validated against consumer repos. **Consumers should pin to a
version listed here, not `@main` and not the latest tag.**

Last validated: 2026-06-17

## Atlas workflows

| Workflow | Tested version | Last validated against | Notes |
|---|---|---|---|
| `reusable-deploy-atlas.yml` | `v1.16.0` | dev-nexus (direct + vpc-job) | Includes `Detect silent-help failure` runtime guard for the vpc-runner ENTRYPOINT footgun. |
| `reusable-verify-schema.yml` | `v1.16.0` | dev-nexus (vpc-job) | Two-pass: `atlas migrate status` + per-table `validate_tables` queries, both via vpc-runner. |
| `reusable-derive-validate-tables.yml` | `v1.16.0` | dev-nexus, rag_research_tool | Derives `validate_tables` from `atlas/migrations/*.sql` + `atlas/schema.hcl`. Closes the 2026-06-13 v7v incident. |

## Terraform workflows

| Workflow | Tested version | Last validated against | Notes |
|---|---|---|---|
| `reusable-terraform-apply.yml` | `v1.6.0` | dev-nexus | Two-phase apply (VPC egress first, then everything else). |
| `reusable-terraform-management.yml` | `v1.6.0` | dev-nexus | |
| `reusable-terraform-stub-plan.yml` | `v1.7.1` | dev-nexus | For PR-time `terraform plan` against a credential-free fixture. |
| `reusable-terraform-validate.yml` | `v1.16.0` | dev-nexus | |
| `reusable-tf-self-heal.yml` | (latest) | dev-nexus | |

## GCP platform actions

| Action | Tested version | Last validated against | Notes |
|---|---|---|---|
| `platform/gcp/auth` | `v1.7.1` | dev-nexus | WIF auth. |
| `platform/gcp/deploy-cloud-run` | `v1.7.1` (dev) / `v1.9.0` (prod canary) | dev-nexus | dev uses `v1.7.1` with `allow_unauthenticated`; prod uses `v1.9.0` with `no_traffic: true` for canary. The version skew is intentional — see the comment in `terraform-apply-v2.yml`. |
| `platform/gcp/build-vpc-runner-image` | `v1.7.1` | dev-nexus | |
| `platform/gcp/ensure-artifact-registry` | `v1.8.1` | dev-nexus | Pinned because it depends on infra-actions#70; do not float to `@v1` without bumping all the v1.x.x calls in the same file. |
| `platform/gcp/import-generic` | `v1.7.1` | dev-nexus | |
| `platform/gcp/health-check` | `v1.7.1` | dev-nexus | |
| `platform/gcp/cleanup-cloud-run-revisions` | `v1.7.1` | dev-nexus | |
| `platform/gcp/run-cloud-run-job` | (latest) | dev-nexus | Used by the reusable-deploy-atlas vpc-job mode. |

## Terraform tool actions

| Action | Tested version | Last validated against | Notes |
|---|---|---|---|
| `tool/terraform/setup` | `v1.7.1` | dev-nexus | |
| `tool/terraform/validate` | `v1.7.1` | dev-nexus | `strict: false` is the consumer-side setting. |
| `tool/terraform/scan-security` | `v1.7.1` | dev-nexus | `severity_threshold: MEDIUM`. |
| `tool/docker/build-push` | `v1.7.1` | dev-nexus | |
| `tool/docker/scan-image` | `v1.7.1` | dev-nexus | `severity_threshold: HIGH`, `exit_on_vuln: false`. |
| `tool/performance/smoke-load` | `v1.7.1` | dev-nexus | |

## Standard CI composite

| Workflow | Tested version | Last validated against | Notes |
|---|---|---|---|
| `reusable-standard-ci.yml` | `v1.22.0` (consumer) / `v1.22.1` (infra-actions internal) | dev-nexus | Pre-commit (yamllint, actionlint, ruff, shellcheck, terraform fmt) + python tests + terraform validate. |

## Versioning policy

- **Minor** (v1.16 → v1.17): additive changes, new optional inputs, docstring updates. Consumers should be able to bump without changes.
- **Major** (v1 → v2): breaking changes to inputs/outputs, removed steps, changed behavior. Consumers must review and update their workflow YAML.
- **Patch** (v1.16.0 → v1.16.1): bug fixes, comment fixes. Safe to bump.

## When a version is added to this matrix

A version is added after it has been:
1. Merged to `main` in `DarojaAI/infra-actions`
2. Tagged with the version number
3. Validated end-to-end in at least one consumer repo (dev-nexus preferred for atlas workflows; rag_research_tool is the secondary validator)
4. The validation run's logs are linked from the table entry above

## Validation gaps (not yet tested)

The following items are referenced by consumer workflows but do not yet have
a "tested version" entry. Treat them as bleeding-edge:

- `platform/gcp/atlas-migrate-via-job` (composite action) — the underlying
  action used by `reusable-deploy-atlas.yml` vpc-job mode. Inherits the
  silent-help detection from the reusable; should be tested in isolation.
- The "Detect silent-help failure" positive-signal check
  (`No migration files to execute` / `^Migrating` / `-- ok `) added in
  `reusable-deploy-atlas.yml` after v1.16.0 — not yet exercised in a
  non-no-op migration through a consumer repo. See PR#XXX (the work tracked
  by this matrix update).

## How to update this file

When you validate a new version end-to-end:

1. Bump the consumer's pin to the new version.
2. Trigger the consumer's atlas/terraform CI on the bump commit.
3. Confirm the run is green and that the artifact log shows the expected
   behavior (e.g., for an atlas bump: a real migration applied, not just
   "No migration files to execute").
4. Update the version + last-validated date in this file.
5. Commit this file change in the same PR that bumps the version in the
   consumer (or in a follow-up).

## Known follow-ups (deferred)

- **Password in `--url` argv**: `reusable-deploy-atlas.yml` ships the database
  password as part of the `--url` argument to the vpc-runner. GHA artifact
  redaction hides the real password, but the pattern is fragile (depends on
  GHA's secret-detection matching the URL). The structural fix is for the
  vpc-runner image to compose the URL from its secret-mounted env vars
  (`POSTGRES_HOST` / `POSTGRES_USER` / `POSTGRES_PASSWORD` / `POSTGRES_DB`)
  and set `PGPASSWORD` for libpq. Deferred until the vpc-runner image is
  reworked.
- **Action version pins**: `actions/checkout@v6`, `google-github-actions/auth@v3`,
  `actions/upload-artifact@v7` are bleeding-edge major versions. Intermittent
  `startup_failure` on the atlas reusables (Jun 17, 14:20–17:50) may be related.
  Pinning to the latest *stable* (`@v4` / `@v2` / `@v4`) is a candidate for a
  separate PR; needs repo-wide coordination since the versions are shared
  across all reusables.
- **Structural check on `succeededCount`**: a `succeededCount == 0` check would
  NOT have caught the silent-help failure (the vpc-runner container exits 0
  even when atlas prints --help and exits 0). The current log-regex is the
  only signal that catches it. A "soft" structural check on
  `status.conditions[type=Completed].status == "True"` could be added as
  belt-and-suspenders, but would be dead code for the actual silent-help
  case. Documented in the Detect silent-help comment block; no action needed.

## Behavioural notes

### Empty `validate_tables` is the expected outcome when the DB is at head

When the live database is already at the head migration and no migrations
are pending, `reusable-derive-validate-tables.yml` produces an empty
`validate_tables` output (zero tables to re-validate = zero SELECT
queries). The downstream `reusable-verify-schema.yml` consumes this
empty multiline string, skips Pass 2 via the `skip=true` gate in "Build
Pass 2 args" (no Cloud Run Job execution, no `VERIFY_RESULT` lines), and
the aggregate step records `pass2_total=0/0/0/0` with `FINAL=SUCCESS`
and the reason "Only Pass 1 ran (validate_tables was empty)".

The empty case is **not** a failure. Both reusables' top-of-file
docstrings cross-reference each other for the full explanation (the
producer side is in `reusable-derive-validate-tables.yml`; the consumer
side is in `reusable-verify-schema.yml`).

This was a red herring in dev-nexus atlas CI run 27736813170
(2026-06-18): the aggregate correctly reported SUCCESS, but Pass 2's
earlier exit-2 surfaced in the UI as a job failure and triggered a
re-run. The behaviour is by design — see the inline notes in both
workflows for the chain-side context.
