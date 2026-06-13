"""dat_contract — parse and validate a `config/dat-contract.yaml` file.

This module is the canonical schema parser for the org's data-contract
pattern (originally lifted from `linux-desktop-seed/config/dat-contract.yaml`).
Used by:
- `shared/validate-environment` action (runtime validation in CI)
- `tool/check/dat-contract-lint` action (CI check that contract is well-formed)
- `tool/check/no-plaintext-secrets` action (which references the contract's
  sensitive paths)
- `shared/generate-secrets-doc` script (which renders the contract to a
  human-readable reference doc)

The contract shape
==================

A `dat-contract.yaml` file looks like this:

```yaml
deploy_env_vars:
  server_name:
    description: "Hetzner server hostname"
    github_var: "SERVER_NAME"
    required: true
  hetzner_location:
    description: "Hetzner datacenter location"
    github_var: "HETZNER_LOCATION"
    required: true

openclaw_env_vars:
  discord_bot_token:
    description: "Discord bot token for OpenClaw gateway"
    github_var: "DISCORD_BOT_TOKEN"
    openclaw_path: "channels.discord.token"
    required: true

secrets:
  hetzner_api_token:
    description: "Hetzner Cloud API token"
    github_secret: "HETZNER_API_TOKEN"
    required: true
```

The top-level keys (`deploy_env_vars`, `openclaw_env_vars`, `secrets`) are
categories. Each entry has:
- A `description` (required)
- Either a `github_var` (for vars) or `github_secret` (for secrets)
- A `required` flag (default: false; **anything in the contract is treated
  as required unless explicitly `required: false`**)
- For `openclaw_env_vars` only: an `openclaw_path` (dotted path into the
  OpenClaw config tree)
- For `secrets` only: optional `transforms` (list of named transforms to
  apply at substitution time)

Top-level categories recognised by this parser:
- `deploy_env_vars` — vars consumed by deploy workflows
- `openclaw_env_vars` — vars consumed by OpenClaw config generation (LDS-specific)
- `secrets` — GH secrets

This parser is generic — it does not understand `openclaw_env_vars`
semantics, only that they're a valid category. Consumers that care about
the OpenClaw path (e.g. the OpenClaw-config generator) check the
`openclaw_path` field on each entry.

Public API
==========

- `parse_contract(path: str | Path) -> Contract`
- `Contract.vars: list[ContractEntry]`        — vars (deploy_env_vars + openclaw_env_vars)
- `Contract.secrets: list[ContractEntry]`     — secrets
- `Contract.to_dict() -> dict`                — for serialisation
- `validate_env(env: dict, contract: Contract) -> list[MissingEntry]`
   — given a {var_name: value} dict (secrets exposed by GH as `secrets.X`),
   return a list of contract entries that are required but not present (empty).

Errors raised
=============

- `ContractParseError` — file missing, malformed YAML, or schema violation
- `ContractSchemaError` — an entry is missing `description`, or has neither
  `github_var` nor `github_secret`, or has both.
"""

from __future__ import annotations

import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

try:
    import yaml
except ImportError:  # pragma: no cover
    print(
        "::error::dat_contract requires PyYAML. "
        "Add `pyyaml` to the consumer repo's requirements.txt or the action's setup step.",
        file=sys.stderr,
    )
    raise


# Top-level categories this parser recognises.
# `openclaw_env_vars` is a real category in the LDS contract but is
# semantically distinct from `deploy_env_vars`. From this parser's
# perspective, both are "vars that should be validated at workflow time."
# The difference is whether a consumer needs the OpenClaw config path.
KNOWN_CATEGORIES = frozenset({"deploy_env_vars", "openclaw_env_vars", "secrets"})


class ContractParseError(Exception):
    """Raised when the contract file is missing, malformed, or violates schema."""


class ContractSchemaError(ContractParseError):
    """Raised when an entry is missing required fields or has conflicting ones."""


@dataclass(frozen=True)
class ContractEntry:
    """One entry in the contract.

    `name` is the dict key under the category (e.g. `server_name`).
    `gh_name` is the value of `github_var` or `github_secret` (e.g. `SERVER_NAME`).
    For secrets, `gh_name` is the same as `name` upper-cased unless explicitly set.
    """

    name: str
    gh_name: str
    description: str
    required: bool
    category: str  # one of KNOWN_CATEGORIES
    openclaw_path: str | None = None
    transforms: tuple[str, ...] = ()

    def to_dict(self) -> dict:
        d = {
            "name": self.name,
            "gh_name": self.gh_name,
            "description": self.description,
            "required": self.required,
            "category": self.category,
        }
        if self.openclaw_path is not None:
            d["openclaw_path"] = self.openclaw_path
        if self.transforms:
            d["transforms"] = list(self.transforms)
        return d


@dataclass(frozen=True)
class Contract:
    """The parsed contract.

    `vars` includes entries from BOTH `deploy_env_vars` and `openclaw_env_vars`
    (they're both vars from the runtime-validator's perspective).
    `secrets` is just the `secrets` category.
    """

    vars: list[ContractEntry] = field(default_factory=list)
    secrets: list[ContractEntry] = field(default_factory=list)
    raw: dict[str, Any] = field(default_factory=dict)

    def to_dict(self) -> dict:
        return {
            "vars": [v.to_dict() for v in self.vars],
            "secrets": [s.to_dict() for s in self.secrets],
        }

    def all_required(self) -> list[ContractEntry]:
        return [e for e in (self.vars + self.secrets) if e.required]

    def all_entries(self) -> list[ContractEntry]:
        return list(self.vars) + list(self.secrets)


def _parse_entry(
    name: str,
    entry: Any,
    category: str,
) -> ContractEntry:
    if not isinstance(entry, dict):
        raise ContractSchemaError(
            f"Entry '{name}' in '{category}' must be a mapping, got {type(entry).__name__}"
        )

    if "description" not in entry or not isinstance(entry["description"], str):
        raise ContractSchemaError(
            f"Entry '{name}' in '{category}' is missing a string 'description' field"
        )

    has_var = "github_var" in entry
    has_secret = "github_secret" in entry
    if has_var == has_secret:  # both or neither
        if has_var:
            raise ContractSchemaError(
                f"Entry '{name}' in '{category}' has both 'github_var' and 'github_secret' — pick one"
            )
        else:
            raise ContractSchemaError(
                f"Entry '{name}' in '{category}' is missing 'github_var' (for deploy_env_vars/"
                f"openclaw_env_vars) or 'github_secret' (for secrets)"
            )

    if category == "secrets":
        gh_name = entry["github_secret"]
    else:
        gh_name = entry["github_var"]

    required = bool(entry.get("required", False))

    openclaw_path = entry.get("openclaw_path")
    if openclaw_path is not None and not isinstance(openclaw_path, str):
        raise ContractSchemaError(
            f"Entry '{name}' has non-string 'openclaw_path': {type(openclaw_path).__name__}"
        )

    transforms = entry.get("transforms", [])
    if not isinstance(transforms, list) or not all(
        isinstance(t, str) for t in transforms
    ):
        raise ContractSchemaError(
            f"Entry '{name}' has 'transforms' that is not a list of strings"
        )

    return ContractEntry(
        name=name,
        gh_name=gh_name,
        description=entry["description"],
        required=required,
        category=category,
        openclaw_path=openclaw_path,
        transforms=tuple(transforms),
    )


def parse_contract(path: str | Path) -> Contract:
    """Parse a dat-contract.yaml file at the given path.

    Raises ContractParseError on any error. The error message is suitable
    for surfacing in CI as a ::error:: annotation.
    """
    p = Path(path)
    if not p.exists():
        raise ContractParseError(f"Contract file not found: {p}")

    try:
        raw = yaml.safe_load(p.read_text())
    except yaml.YAMLError as e:
        raise ContractParseError(f"Malformed YAML in {p}: {e}") from e

    if not isinstance(raw, dict):
        raise ContractSchemaError(
            f"Top-level of {p} must be a YAML mapping (e.g. `deploy_env_vars: ...`), "
            f"got {type(raw).__name__}"
        )

    vars_: list[ContractEntry] = []
    secrets: list[ContractEntry] = []

    unknown_keys = set(raw.keys()) - KNOWN_CATEGORIES
    if unknown_keys:
        raise ContractSchemaError(
            f"Unknown top-level categories in {p}: {sorted(unknown_keys)}. "
            f"Known: {sorted(KNOWN_CATEGORIES)}"
        )

    for category in ("deploy_env_vars", "openclaw_env_vars"):
        section = raw.get(category, {})
        if section is None:
            continue
        if not isinstance(section, dict):
            raise ContractSchemaError(
                f"Section '{category}' in {p} must be a mapping, got {type(section).__name__}"
            )
        for name, entry in section.items():
            vars_.append(_parse_entry(name, entry, category))

    secrets_section = raw.get("secrets", {})
    if secrets_section is None:
        secrets_section = {}
    if not isinstance(secrets_section, dict):
        raise ContractSchemaError(
            f"Section 'secrets' in {p} must be a mapping, got {type(secrets_section).__name__}"
        )
    for name, entry in secrets_section.items():
        secrets.append(_parse_entry(name, entry, "secrets"))

    # Defensive: detect duplicate gh_names within the same category.
    # (Across categories is OK — e.g. a var and a secret can share a name.)
    for cat_name, cat in (("vars", vars_), ("secrets", secrets)):
        seen: set[str] = set()
        for e in cat:
            if e.gh_name in seen:
                raise ContractSchemaError(
                    f"Duplicate {cat_name} github_var/github_secret: '{e.gh_name}' "
                    f"appears more than once in the contract"
                )
            seen.add(e.gh_name)

    return Contract(vars=vars_, secrets=secrets, raw=raw)


@dataclass(frozen=True)
class MissingEntry:
    """A contract entry that was required but is missing from the env."""

    entry: ContractEntry
    reason: str  # "empty" or "not_present"


def validate_env(env: dict[str, str], contract: Contract) -> list[MissingEntry]:
    """Given a {gh_name: value} dict (the env at workflow time), return the
    list of required contract entries that are missing or empty.

    `env` keys are the UPPER_CASE GH names (`SERVER_NAME`, not `server_name`).
    The caller is responsible for providing the right shape: in a GH
    composite action, the env comes from the workflow's `secrets.X` and
    `vars.X` expansions (or a `secrets` env-var scope in the action's run).
    """
    missing: list[MissingEntry] = []
    for entry in contract.all_required():
        val = env.get(entry.gh_name)
        if val is None:
            missing.append(MissingEntry(entry=entry, reason="not_present"))
        elif val == "":
            missing.append(MissingEntry(entry=entry, reason="empty"))
    return missing


# ─────────────────────────────────────────────────────────────────────
# CLI entry point (for shell consumers)
# ─────────────────────────────────────────────────────────────────────


def _cli() -> int:
    """Entry point for `python3 -m dat_contract <contract-path> [<gh-name>...]`.

    With no extra args: validates the contract is well-formed, prints the
    parsed structure as JSON, exits 0.
    With one or more extra args: treats them as a list of GH names, prints
    the matching contract entries (or all if no names given). Exit 0.

    The script intentionally does NOT validate env presence — that's
    the job of `validate_env` from a workflow context. The CLI is for
    `dat-contract-lint` and human inspection.
    """
    if len(sys.argv) < 2:
        print(
            "Usage: python3 -m dat_contract <contract-path> [<gh-name>...]",
            file=sys.stderr,
        )
        return 2

    contract_path = sys.argv[1]
    try:
        contract = parse_contract(contract_path)
    except ContractParseError as e:
        print(f"::error::{e}", file=sys.stderr)
        return 1

    if len(sys.argv) == 2:
        # Lint mode: print the parsed structure, exit 0.
        import json

        print(json.dumps(contract.to_dict(), indent=2))
        return 0

    # Lookup mode: print entries matching the given gh_names.
    import json

    targets = set(sys.argv[2:])
    matches = [e for e in contract.all_entries() if e.gh_name in targets]
    print(json.dumps([e.to_dict() for e in matches], indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(_cli())
