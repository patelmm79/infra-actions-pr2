#!/usr/bin/env bash
# =============================================================================
# Regression guard for pre-flight plan-error surfacing (2026-06-15).
# =============================================================================
# The pre-flight's `terraform plan` invocation was using
# `>/dev/null 2>&1`, which silently discarded both stdout and stderr on
# failure. That made every plan failure look identical from the workflow
# log ("Terraform plan failed. Cannot verify safety."), which is unsafe
# for a safety check: the operator couldn't tell whether the failure
# was a missing variable, a stale state, an auth problem, or an
# actual destructive plan.
#
# Discovered in 2026-06-15 on the eai dispatch
# (DarojaAI/rag_research_tool#799). The pre-flight was failing because
# the composite's `TF_VAR_*` env block did not propagate to the
# pre-flight sub-step, and the silenced stderr meant we couldn't see
# the "Error: No value for required variable" message that would have
# pointed at the fix.
#
# The fix: capture the plan output to a file, and on failure echo it
# to the workflow log (both as ::error:: lines and as a fenced
# code block in the report). The exact wording is not asserted; only
# the contract (no silent silencing; surfaced on failure) is.
#
# This test asserts:
# 1. The pre-flight no longer uses `>/dev/null 2>&1` on the
#    `terraform plan` invocation. (Capture to a file/variable is OK.)
# 2. The pre-flight's failure path echoes the captured plan output
#    to the workflow log (i.e. uses `head`/`cat`/`sed`/etc. on a
#    captured-plan variable, NOT just `echo "::error::..."`).
# 3. The pre-flight's failure path includes the captured plan
#    output in the markdown report (so the report artifact also
#    contains the plan error, not just a one-line "Plan failed").
# =============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# v1.20.6 refactor: the terraform-plan invocations and the
# plan-failure handler were extracted from action.yml into
# audit.sh. Update 2026-06-16: the test must point at audit.sh
# to find the actual code. The patterns being checked
# (no `>/dev/null 2>&1`, captured plan var in failure path,
# captured plan var in report) all live in audit.sh.
SCRIPT="${REPO_ROOT}/tool/terraform/pre-flight/audit.sh"

fail() { echo "::error::$1"; exit 1; }

[[ -f "$SCRIPT" ]] || fail "audit.sh not found at $SCRIPT"

# --- 1. The pre-flight no longer uses `>/dev/null 2>&1` on the
#        `terraform plan` invocation. We use a Python helper for
#        line-by-line inspection because grep -A/-B on a multiline
#        shell command in a YAML scalar is fragile.
if ! python3 - "$SCRIPT" <<'PY'
import re, sys
with open(sys.argv[1]) as f:
    content = f.read()
# Find any line that starts the `terraform plan` invocation
# (allowing for an `if !` prefix). Assert none of them redirect
# to /dev/null.
m = re.search(
    r'^(?:if !\s+)?terraform\s+plan\b[^\n]*(?:\n[^\n]*)*?',
    content, re.MULTILINE
)
if m is None:
    sys.exit(0)  # No plan invocation found; nothing to assert.
block = m.group(0)
if '>/dev/null 2>&1' in block or '> /dev/null 2>&1' in block:
    sys.exit(1)
sys.exit(0)
PY
then
    fail "pre-flight's 'terraform plan' invocation still uses '>/dev/null 2>&1' which silently discards plan errors. Replace with capture-then-echo-on-failure (see pre-flight v1.19.9)."
fi

# --- 2. The pre-flight's failure path references a captured plan
#        output variable. The exact name (PLAN_LOG vs PLAN_STDERR
#        vs $plan_output) is not asserted; only the contract
#        (captured plan output is referenced in the failure handler)
#        is.
if ! python3 - "$SCRIPT" <<'PY'
import re, sys
with open(sys.argv[1]) as f:
    content = f.read()
m = re.search(
    r'if\s+!\s+terraform\s+plan\b.*?\n(.*?)\n\s*fi\b',
    content, re.DOTALL
)
if m is None:
    sys.exit(1)  # No `if ! terraform plan` block found.
block = m.group(1)
# Look for any reference to a captured plan var. Allow both
# ${PLAN_LOG} and $PLAN_LOG forms.
if re.search(r'\$\{?PLAN_(LOG|STDERR|OUTPUT|ERR)\b', block, re.IGNORECASE):
    sys.exit(0)
sys.exit(1)
PY
then
    fail "pre-flight's plan-failure handler does not reference a captured plan output variable (e.g. \$PLAN_LOG). Add an echo/head/cat on it so future plan failures are diagnosable from the run log."
fi

# --- 3. The pre-flight's failure path includes the captured plan
#        output in the markdown report. Look for an `echo ... >>
#        "$REPORT_FILE"` that references the captured plan var.
if ! python3 - "$SCRIPT" <<'PY'
import re, sys
with open(sys.argv[1]) as f:
    content = f.read()
m = re.search(
    r'if\s+!\s+terraform\s+plan\b.*?\n(.*?)\n\s*fi\b',
    content, re.DOTALL
)
if m is None:
    sys.exit(1)
block = m.group(1)
# Look for the report-file writes that include the captured plan var.
# Allow the variable to be referenced with or without braces.
if re.search(r'>>\s*"\$REPORT_FILE".*\$PLAN_(LOG|STDERR|OUTPUT|ERR)', block, re.IGNORECASE) \
   or re.search(r'\$PLAN_(LOG|STDERR|OUTPUT|ERR).*>>\s*"\$REPORT_FILE"', block, re.IGNORECASE) \
   or re.search(r'head\s+-n\s+\d+.*\$\{?PLAN_.*>>\s*"\$REPORT_FILE"', block, re.IGNORECASE):
    sys.exit(0)
sys.exit(1)
PY
then
    fail "pre-flight's plan-failure handler does not include the captured plan output in the markdown report. Future on-call operators who only look at the report artifact should still see the plan error."
fi

echo "✅ tool/terraform/pre-flight/audit.sh passes the plan-error surfacing regression test."
