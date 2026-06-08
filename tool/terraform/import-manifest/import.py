#!/usr/bin/env python3
"""
import.py — Read a Terraform import manifest and import each entry.

Supports both JSON and YAML manifests. For YAML, requires `pyyaml` (will
auto-install into the user site-packages on first run if missing).

Manifest schema (JSON example):
{
  "imports": [
    {
      "resource": "google_secret_manager_secret.github_token",
      "id": "projects/{project_id}/secrets/{secret_prefix}-github-token",
      "condition": "import_if_exists",  // currently the only supported mode
      "variables": {
        "project_id": "$GCP_PROJECT",
        "secret_prefix": "$SECRET_PREFIX"
      }
    }
  ]
}

The `id` string and `variables` values support ${VAR_NAME} or $VAR_NAME
substitution, sourced from environment variables.

Usage:
  ./import.py <manifest_path> <terraform_dir> [var_file]

Exit codes:
  0 — All entries handled (imported or already in state)
  1 — One or more imports failed
  2 — Manifest parse error or missing file
"""
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path


def ensure_yaml_support():
    """Make sure PyYAML is importable. Installs user-local copy if needed."""
    try:
        import yaml  # noqa: F401
        return True
    except ImportError:
        pass
    if shutil.which("python3") is None:
        return False
    print("::notice::PyYAML not found; installing user-local copy (one-time)…")
    try:
        subprocess.run(
            [sys.executable, "-m", "pip", "install", "--user", "--quiet", "pyyaml"],
            check=True,
            timeout=120,
        )
        # Re-test
        try:
            import yaml  # noqa: F401
            return True
        except ImportError:
            return False
    except Exception as e:  # subprocess.CalledProcessError, TimeoutExpired, etc.
        print(f"::warning::Failed to install PyYAML: {e}")
        return False


def load_manifest(path: Path) -> dict:
    """Load a JSON or YAML manifest. Detects by file suffix."""
    if not path.is_file():
        print(f"::error::Manifest file not found: {path}")
        sys.exit(2)

    text = path.read_text()
    suffix = path.suffix.lower()
    if suffix in (".yml", ".yaml"):
        if not ensure_yaml_support():
            print("::error::PyYAML not available; cannot parse YAML manifest.")
            print("::error::Either install pyyaml or convert the manifest to JSON.")
            sys.exit(2)
        import yaml
        try:
            data = yaml.safe_load(text)
        except yaml.YAMLError as e:
            print(f"::error::YAML parse error: {e}")
            sys.exit(2)
    else:
        # Default to JSON
        try:
            data = json.loads(text)
        except json.JSONDecodeError as e:
            print(f"::error::JSON parse error: {e}")
            sys.exit(2)

    if not isinstance(data, dict) or "imports" not in data:
        print("::error::Manifest must be a top-level object with an 'imports' array.")
        sys.exit(2)

    if not isinstance(data["imports"], list):
        print("::error::'imports' must be an array.")
        sys.exit(2)

    return data


_SHELL_VAR_RE = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)")
_MANIFEST_VAR_RE = re.compile(r"\{([A-Za-z_][A-Za-z0-9_]*)\}")


def expand_env(text: str) -> str:
    """
    Expand ${VAR} and $VAR tokens from the process environment.
    Issues a warning for unresolved variables but leaves the placeholder
    in place so misconfigurations are visible rather than silently dropped.
    """
    if not isinstance(text, str):
        return text

    def replace(match: re.Match) -> str:
        name = match.group(1) or match.group(2)
        value = os.environ.get(name, "")
        if not value:
            print(
                f"::warning::Variable {name!r} is unset — leaving placeholder in string."
            )
        return value

    return _SHELL_VAR_RE.sub(replace, text)


def expand_variables(text: str, variables: dict | None) -> str:
    """
    Two-pass expansion:
      1. Substitute {var} tokens in `text` from the manifest's `variables` dict
         (each value first env-expanded).
      2. Substitute any remaining ${ENV} or $ENV tokens from the environment.

    This matches the example in #37:
        id: "projects/{project_id}/secrets/{secret_prefix}-github-token"
        variables: { project_id: "${GCP_PROJECT}" }
    """
    if not isinstance(text, str):
        return text

    variables = variables or {}
    resolved: dict[str, str] = {
        k: expand_env(str(v)) for k, v in variables.items()
    }

    def replace_curly(match: re.Match) -> str:
        name = match.group(1)
        if name in resolved:
            return resolved[name]
        print(
            f"::warning::Manifest variable {name!r} not declared; leaving placeholder."
        )
        return match.group(0)

    text = _MANIFEST_VAR_RE.sub(replace_curly, text)

    # Final pass: expand any remaining env-style vars.
    return expand_env(text)


def parse_entry(entry: dict, index: int) -> dict:
    """Validate and expand a single import entry."""
    if not isinstance(entry, dict):
        print(f"::warning::imports[{index}] is not an object — skipping.")
        return None
    resource = entry.get("resource")
    rid = entry.get("id")
    if not resource or not rid:
        print(
            f"::warning::imports[{index}] missing 'resource' or 'id' — skipping. "
            f"Got: {entry!r}"
        )
        return None
    variables = entry.get("variables") or {}
    if not isinstance(variables, dict):
        print(
            f"::warning::imports[{index}].variables must be an object — ignoring."
        )
        variables = {}
    condition = entry.get("condition") or "import_if_exists"
    if condition != "import_if_exists":
        print(
            f"::warning::imports[{index}].condition {condition!r} unsupported; "
            "defaulting to 'import_if_exists'."
        )
    return {
        "resource": str(resource),
        "id": expand_variables(str(rid), variables),
        "condition": "import_if_exists",
    }


def resource_in_state(terraform_dir: Path, address: str) -> bool:
    """Return True if the address is already in the Terraform state."""
    try:
        result = subprocess.run(
            ["terraform", "state", "list"],
            cwd=str(terraform_dir),
            capture_output=True,
            text=True,
            timeout=60,
        )
    except FileNotFoundError:
        print("::error::`terraform` binary not found in PATH.")
        sys.exit(1)
    except subprocess.TimeoutExpired:
        print("::warning::`terraform state list` timed out; assuming not in state.")
        return False

    if result.returncode != 0:
        # Missing or unreadable state file → treat as empty state
        return False
    for line in result.stdout.splitlines():
        if line.strip() == address:
            return True
    return False


def do_import(terraform_dir: Path, address: str, rid: str, var_file: str) -> bool:
    """Run `terraform import` and return True on success."""
    cmd = ["terraform", "import"]
    if var_file:
        cmd += [f"-var-file={var_file}"]
    cmd += [address, rid]
    try:
        result = subprocess.run(
            cmd,
            cwd=str(terraform_dir),
            capture_output=True,
            text=True,
            timeout=300,
        )
    except subprocess.TimeoutExpired:
        print(f"::warning::Import timed out for {address}.")
        return False

    if result.returncode != 0:
        print(f"::warning::Import failed for {address}:")
        # Print last few lines of stderr for context
        for line in result.stderr.splitlines()[-10:]:
            print(f"    {line}")
        return False

    # Best-effort untaint
    subprocess.run(
        ["terraform", "untaint", address],
        cwd=str(terraform_dir),
        capture_output=True,
        timeout=60,
    )
    return True


def main() -> int:
    if len(sys.argv) < 3:
        print("Usage: import.py <manifest_path> <terraform_dir> [var_file]")
        return 2

    manifest_path = Path(sys.argv[1])
    terraform_dir = Path(sys.argv[2])
    var_file = sys.argv[3] if len(sys.argv) > 3 else ""

    if not terraform_dir.is_dir():
        print(f"::error::Terraform dir not found: {terraform_dir}")
        return 2

    if var_file and not Path(var_file).is_file():
        print(f"::warning::var_file {var_file!r} does not exist; ignoring.")

    manifest = load_manifest(manifest_path)
    print(
        f"Loaded manifest with {len(manifest['imports'])} import entries "
        f"from {manifest_path}."
    )

    imported = 0
    already_present = 0
    failed = 0
    skipped = 0
    failed_addresses: list[str] = []

    for i, raw_entry in enumerate(manifest["imports"]):
        entry = parse_entry(raw_entry, i)
        if entry is None:
            skipped += 1
            continue

        address = entry["resource"]
        rid = entry["id"]
        print(f"\n[{i + 1}/{len(manifest['imports'])}] {address}")
        print(f"  id:    {rid}")
        print(f"  where: {'present' if resource_in_state(terraform_dir, address) else 'absent'}")

        if resource_in_state(terraform_dir, address):
            print("  → already imported; skipping.")
            already_present += 1
            continue

        print("  → importing…")
        if do_import(terraform_dir, address, rid, var_file):
            imported += 1
        else:
            failed += 1
            failed_addresses.append(address)

    # Summary
    print("")
    print("=== Import Summary ===")
    print(f"Imported:        {imported}")
    print(f"Already present: {already_present}")
    print(f"Skipped:         {skipped}")
    print(f"Failed:          {failed}")
    print("======================")
    if failed_addresses:
        print("Failed addresses:")
        for addr in failed_addresses:
            print(f"  - {addr}")

    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
