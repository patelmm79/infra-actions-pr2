# Contributing to DarojaAI/infra-actions

## Composite Action Authoring Rules

This repository ships composite actions. These have constraints that regular actions or reusable workflows do not.

### Composite Action Input Constraints

**Inputs must be strings.** GitHub Actions does not support YAML sequences (`[...]`) as composite action input values. The runner rejects them at parse time with:

```
Unexpected type 'SequenceToken' encountered while reading 'inputs value'. The type 'StringToken' was expected.
```

Workaround: use YAML folded strings (`>-`) or plain quoted strings for array-like values.

```yaml
# WRONG — rejected at parse time
args: ["atlas", "migrate", "apply"]

# CORRECT — a plain string, passed to the script which parses it
args: >-
  ["atlas", "migrate", "apply"]
```

If you need to pass structured data (arrays, objects) from a composite action input, pass it as a JSON string and parse it inside the action with `python3 -c "import json; ..."` or similar.

### Script Permissions

Any `scripts/*.py`, `scripts/*.sh`, or similar files called from a composite action step must be made executable before invocation:

```yaml
- shell: bash
  run: |
    chmod +x "${GITHUB_ACTION_PATH}/scripts/build-overrides.py"
    "${GITHUB_ACTION_PATH}/scripts/build-overrides.py" "$ARGS" "$ENV_VARS"
```

Using `$(dirname "${BASH_SOURCE[0]}")` inside composite actions resolves relative to the calling workflow's working directory, not the action directory. Use `"${GITHUB_ACTION_PATH}"` instead (set automatically by GitHub Actions; falls back to `$PWD`).

### Naming Conventions

Cloud Run Job names must follow GCP naming rules: lowercase, 1–51 chars, alphanumeric + hyphens.

| Resource | Naming convention |
|----------|-------------------|
| VPC runner job | `$(REPO_NICKNAME)-$(ENV)-vpc-runner` |
| Atlas migrate job | Use the VPC runner job name directly |
| Cloud Run service | `$(REPO_NICKNAME)-$(ENV)` |
| Cloud Run job suffix | `-vpc-runner` (not `-atlas-migrate`) |

When adding new GCP resources, prefix with `REPO_NICKNAME` and suffix with the environment. Avoid project-specific identifiers in the action itself.

### Adding a New Action

1. Create `platform/gcp/my-action/action.yml` (or appropriate subdirectory).
2. Add `runs.using: composite`.
3. All inputs must be declared with `description` and `required` (if applicable).
4. Run `actionlint` locally before committing: `./actionlint -color`.
5. All composite action input values must be strings — validate with the CI check.
6. Any helper scripts must exist and be checked executable by the CI workflow.
7. Document the action in `README.md` under the appropriate section.

### Releasing

This repository uses semantic-release. See [README.md](README.md#releasing) for commit convention details.

Releases are tagged as `vMAJOR.MINOR.PATCH` on the `main` branch. Consumer repos should pin to a specific tag (e.g. `@v1.2.3`) or `main` for latest. Pinning to a tag is recommended for production CI.
### Pushing from CI Workflows

Branch protection rules block direct `git push origin <branch>` from CI bots. Use the API token instead:

```bash
git push "https://x-access-token:${GITHUB_TOKEN}@github.com/${{ github.repository }}" "$BRANCH" --force
```

Or use the reusable `commit-via-pr` workflow from `infra-actions` to create a branch and open a PR in one step. See `.github/workflows/reusable-commit-via-pr.yml`.
