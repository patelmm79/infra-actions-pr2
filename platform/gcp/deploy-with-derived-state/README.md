# `platform/gcp/deploy-with-derived-state`

Composite GitHub Action: deploy a container image to Google Cloud Run
with **static** env vars, then write back **derived** env vars sourced
from sibling terraform modules (Neo4j in v1), and verify the full set
is set on the running revision before returning.

## Why this exists

Prior to this composite, consumers that needed a derived env var
(e.g. a wiki service needing `NEO4J_URI` sourced from a sibling Neo4j
terraform root) had to chain:

1. A `deploy-cloud-run` step with the static env vars.
2. A `deploy-neo4j` step (or a separate `deploy-neo4j.yml` workflow
   call) to provision / refresh the Neo4j VM.
3. A manual `gcloud run services update --update-env-vars` step to
   merge the derived env var onto the running revision.
4. A `verify` step (often a long `jq` + bash block) to assert the
   derived env var is set and matches the expected scheme.

The chain works, but the *contract between the producer and the
verifier is implicit*. The verifier can fire before the producer has
run, leading to "verify failed: `NEO4J_URI` not set" runs even when
the deploy itself was correct. See
[DarojaAI/rag_research_tool#799](https://github.com/DarojaAI/rag_research_tool/issues/799)
for the real-world case where this bit us.

This composite guarantees: **by the time it returns success, every
declared derived env var is set on the running revision and verified
against a per-scheme regex.** If any of those steps fail, the
composite fails the workflow.

## Usage

```yaml
- uses: DarojaAI/infra-actions/platform/gcp/deploy-with-derived-state@v1
  with:
    project_id: my-project
    region: us-central1
    service_name: my-service
    image: gcr.io/my-project/my-service:latest

    # Static env vars — set during the initial deploy.
    env_vars: |
      {
        "POSTGRES_HOST": "10.0.0.5",
        "NEO4J_USERNAME": "neo4j"
      }

    # Derived env vars — resolved post-deploy, merged via
    # `gcloud run services update --update-env-vars`.
    derived_env_vars: |
      [
        {"name": "NEO4J_URI", "source": "neo4j"}
      ]

    # Neo4j passthroughs (required iff derived_env_vars contains a
    # neo4j entry).
    neo4j_zone: us-central1-b
    neo4j_deployment_name: my-service-neo4j
    neo4j_password: ${{ secrets.NEO4J_PASSWORD }}
    neo4j_network_id: projects/.../networks/my-service-vpc
    neo4j_subnet_id: projects/.../subnetworks/my-service-vpc-...
    neo4j_subnet_cidr: 10.0.0.0/24

    # deploy-cloud-run passthroughs
    allow_unauthenticated: "true"
```

## Inputs

| Name | Type | Required | Default | Description |
|---|---|---|---|---|
| `project_id` | string | yes | — | GCP project ID. |
| `region` | string | yes | — | GCP region (e.g. `us-central1`). |
| `service_name` | string | yes | — | Name of the Cloud Run service. |
| `image` | string | yes | — | Full container image URI. |
| `env_vars` | string | no | `"{}"` | JSON object of **static** env vars, set during the initial deploy via `gcloud run deploy --set-env-vars`. |
| `allow_unauthenticated` | boolean | no | `"false"` | Pass-through to `deploy-cloud-run`. |
| `no_traffic` | boolean | no | `"false"` | Pass-through to `deploy-cloud-run`. When `true`, the composite still resolves and writes back derived env vars onto this no-traffic revision; the consumer is responsible for shifting traffic. |
| `derived_env_vars` | string | no | `"[]"` | JSON array of **derived** env vars. Each entry: `{"name":"<env_var_name>","source":"<producer>","scheme?":"<scheme>","port?":<port>}`. v1 supports `source: "neo4j"` only. |
| `neo4j_zone` | string | required if neo4j entry | — | Pass-through to `deploy-neo4j`. |
| `neo4j_deployment_name` | string | required if neo4j entry | — | Pass-through to `deploy-neo4j`. |
| `neo4j_password` | string | required if neo4j entry | — | Pass-through to `deploy-neo4j` (sensitive). |
| `neo4j_network_id` | string | required if neo4j entry | — | Pass-through to `deploy-neo4j`. |
| `neo4j_subnet_id` | string | required if neo4j entry | — | Pass-through to `deploy-neo4j`. |
| `neo4j_subnet_cidr` | string | required if neo4j entry | — | Pass-through to `deploy-neo4j`. |
| `neo4j_machine_type` | string | no | `"e2-medium"` | Pass-through to `deploy-neo4j`. |
| `neo4j_assign_external_ip` | string | no | `"true"` | Pass-through to `deploy-neo4j`. |
| `neo4j_import_existing` | string | no | `"true"` | Pass-through to `deploy-neo4j`. |
| `neo4j_auto_approve` | string | no | `"true"` | Pass-through to `deploy-neo4j`. |
| `neo4j_timeout_minutes` | string | no | `"15"` | Pass-through to `deploy-neo4j`. |

## Outputs

| Name | Type | Description |
|---|---|---|
| `service_url` | string | URL of the deployed Cloud Run service (from `deploy-cloud-run`). |
| `neo4j_bolt_url` | string | Resolved bolt URL (from `deploy-neo4j`). Only present if `derived_env_vars` contained an entry with `source="neo4j"`. |
| `neo4j_state_changed` | string | `"true"` if the Neo4j apply changed state. Mirrors `deploy-neo4j`'s `state_changed` output. |

## Internal flow

1. **Validate `derived_env_vars`.** Fail fast on unknown `source` values
   so the consumer gets a clear error before any deploy runs.
2. **Deploy to Cloud Run** with the static `env_vars` (calls
   `deploy-cloud-run@v1.9.0`).
3. **Resolve Neo4j derived state** (calls `deploy-neo4j@v1.9.0`) — only
   if `derived_env_vars` contains a `neo4j` entry. Reads
   `neo4j_bolt_url` from the output.
4. **Write back derived env vars** via
   `gcloud run services update --update-env-vars` (merges, does not
   replace). The merge semantics matter: `--set-env-vars` (used by
   `deploy-cloud-run`) would wipe the static env vars we just set.
   Skipped if the Neo4j apply was a no-op (`state_changed != "true"`)
   to avoid triggering a no-op revision update.
5. **Verify** every declared derived env var is set on the service,
   matches the per-source scheme regex, and is not a loopback address.

## Extension point: adding a new `source` enum value

To add a new producer (e.g. `redis`):

1. **The producer action must exist** in this repo
   (`platform/gcp/deploy-<name>/`) and expose at least one output whose
   value can be formatted into a URL (e.g. `redis_internal_ip`).
2. **Add a new branch to the composite's `Resolve <source> derived
   state` step** (or add a new step for the new source), calling the
   producer action and reading its output.
3. **Add the new value to the `derived_env_vars` schema** by updating
   the validation in `action.yml`'s first step to accept the new
   source, and updating the `Write back derived env vars` step's
   `MERGE_ARGS` jq to handle the new source.
4. **Add new top-level `<source>_*` inputs** to `action.yml` that
   the consumer passes through, with the same `required if entry
   present` pattern as `neo4j_*`.
5. **Update the verify step's scheme regex** to accept the new
   scheme (e.g. `redis://`).
6. **Update this README** with the new source in the supported list
   and a worked example.

No code in the consumer workflow needs to change — the consumer just
adds a new entry to their `derived_env_vars:` list.

## Error cases

- **Empty `neo4j_bolt_url` from `deploy-neo4j`.** Composite fails
  with `::error::` and a clear message. The composite *promotes*
  the warning that `deploy-neo4j.yml:158` issues (an empty bolt
  URL with `exit 0`) to a hard failure, because the consumer
  explicitly asked for the derived env var.
- **Verify step finds an unset, `localhost`, or malformed value.**
  Composite fails with a clear `::error::` for each failure.
- **Unknown `source` enum value in `derived_env_vars`.** Composite
  fails at parse time with the supported values listed.
- **`deploy-neo4j` apply was a no-op** (`state_changed != "true"`).
  The writeback is skipped; verify still runs and confirms the
  existing bolt URL matches the expected regex. This preserves the
  idempotency of the existing manual writeback in
  `rag_research_tool/.github/workflows/deploy-neo4j.yml`.

## Versioning

This composite is `v1.x.x`. The consumer should pin to `@v1` (floats
to latest v1.x.x) for normal use, or to a specific tag
(e.g. `@v1.10.0`) when developing the consumer PR before the
composite's release is published.

The first release of this composite will be tagged by
`semantic-release` based on the landing commit message convention
(`feat: ...` triggers a minor bump).

## Test harness

Tests live in `tests/deploy-with-derived-state/`. v1 ships with a
shell-based smoke test that asserts the composite's `action.yml`
parses, declares the documented inputs and outputs, and validates
the `derived_env_vars` schema correctly. End-to-end tests (against
a real GCP project) are a follow-up; the `deploy-neo4j` action it
depends on does not currently have CI-run tests either, so we're
not regressing.
