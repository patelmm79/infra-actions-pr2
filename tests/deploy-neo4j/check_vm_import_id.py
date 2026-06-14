#!/usr/bin/env python3
"""Regression guard for DarojaAI/infra-actions#92.

Asserts that the VM import ID in platform/gcp/deploy-neo4j/action.yml
uses the `-instance` suffix that the upstream
google-cloud-terraform-neo4j-1/ce module appends to the
`goog_cm_deployment_name` variable.

Usage: check_vm_import_id.py <path-to-action.yml>

Exits 0 on pass, 1 on fail. On fail, prints the offending line to stderr.
"""

import sys


def main(action_path: str) -> int:
    with open(action_path) as f:
        content = f.read()
    lines = content.splitlines()
    bad = []
    for i, line in enumerate(lines):
        if "import_if_exists" in line and "google_compute_instance.neo4j" in line:
            # The import_if_exists call is multi-line. Look at the
            # next 3 non-comment lines for the actual import ID.
            for j in range(i + 1, min(i + 4, len(lines))):
                stripped = lines[j].strip()
                if not stripped or stripped.startswith("#"):
                    continue
                if "instances/${NAME}-instance" not in lines[j]:
                    bad.append((j + 1, lines[j]))
                break
    if bad:
        for ln, line in bad:
            print(
                f"line {ln}: VM import missing '-instance' suffix: {line!r}",
                file=sys.stderr,
            )
        return 1
    return 0


if __name__ == "__main__":
    if len(sys.argv) != 2:
        print(f"usage: {sys.argv[0]} <path-to-action.yml>", file=sys.stderr)
        sys.exit(2)
    sys.exit(main(sys.argv[1]))
