# infra-actions documentation

This directory hosts cross-cutting documentation for the DarojaAI/infra-actions
repository. The composite actions and reusable workflows themselves live in
`platform/`, `resilience/`, `shared/`, and `tool/` — see the top-level
[README.md](../README.md) for the action catalog.

## Contents

| File | Purpose |
|---|---|
| [REUSABLE_MODULE_PATTERNS.md](REUSABLE_MODULE_PATTERNS.md) | Universal patterns for building reusable Terraform, Python, and Node modules (canonical structure, versioning, contract enforcement). |
| [github-actions-wif-setup.md](github-actions-wif-setup.md) | GitHub Actions + GCP Workload Identity Federation (WIF) setup guide — no long-lived service-account keys. |
| [patterns/deployment-pattern.md](patterns/deployment-pattern.md) | The 12-canonical-variables GitHub Actions deployment pattern for Cloud Run services. |

## Why these docs live here

These guides describe **patterns that apply to every DarojaAI repository** —
not just dev-nexus. They were originally written in the dev-nexus docs/ tree
because that's where the user first worked through the problems, but their
correct home is alongside the reusables they document.

If you're consuming these patterns from another DarojaAI repo, see the
top-level [README.md](../README.md) for the action catalog and
[CONTRIBUTING.md](../CONTRIBUTING.md) for the composite-action authoring
guide.
