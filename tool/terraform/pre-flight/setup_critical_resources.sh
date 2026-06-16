#!/usr/bin/env bash
# Helper for tool/terraform/pre-flight: reads the multi-line
# CRITICAL_RESOURCES env var and writes it to $GITHUB_ENV.
# Kept as a separate file (not inlined in action.yml) because the
# action template limit is 21000 chars per expression; an inlined
# heredoc with the input expansion in the audit step's run block
# pushed the rendered run block over the limit.
set -euo pipefail
{
  echo "CRITICAL_RESOURCES<<EOF"
  echo "$CRITICAL_RESOURCES"
  echo "EOF"
} >> "$GITHUB_ENV"
