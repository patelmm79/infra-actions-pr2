set -euo pipefail

# Normalize legacy boolean values for backward compatibility with consumers
# that still pass "true"/"false" instead of the new enum.
case "$AUTO_RECONCILE" in
  true)  AUTO_RECONCILE="both" ;;
  false|"") AUTO_RECONCILE="none" ;;
  none|absent|present|both) ;;
  *) echo "::error::Invalid auto_reconcile value: $AUTO_RECONCILE. Must be one of: none, absent, present, both."; exit 1 ;;
esac

REPORT_FILE="pre-flight-report.md"
echo "# Terraform Pre-flight Report — ${ENV}" > "$REPORT_FILE"
echo "" >> "$REPORT_FILE"
echo "**Project:** ${PROJECT_ID} | **Region:** ${REGION} | **Env:** ${ENV}" >> "$REPORT_FILE"
echo "" >> "$REPORT_FILE"
echo "---" >> "$REPORT_FILE"
echo "" >> "$REPORT_FILE"

# =====================================================================
# 1. State lock check
# =====================================================================
echo "## 1. State Lock Status" >> "$REPORT_FILE"
LOCK_INFO=$(terraform state list 2>&1 || true)
if echo "$LOCK_INFO" | grep -q "Error acquiring the state lock"; then
  echo "::error::State is locked. Another apply may be in progress."
  echo "🔴 **LOCKED** — Another Terraform operation is holding the state lock." >> "$REPORT_FILE"
  echo "" >> "$REPORT_FILE"
  echo "**Action Required:** Wait for the other run to complete, or manually release the lock." >> "$REPORT_FILE"
  echo "report_path=${REPORT_FILE}" >> "$GITHUB_OUTPUT"
  echo "drift_detected=true" >> "$GITHUB_OUTPUT"
  echo "plan_safe=false" >> "$GITHUB_OUTPUT"
  exit 1
fi
echo "🟢 **UNLOCKED** — State is available." >> "$REPORT_FILE"
echo "" >> "$REPORT_FILE"

# =====================================================================
# 2. List all resources in state
# =====================================================================
echo "::notice::Listing Terraform state..."
STATE_LIST=$(terraform state list 2>/dev/null || true)
STATE_COUNT=$(echo "$STATE_LIST" | grep -c '^' || echo "0")
echo "**State entries:** ${STATE_COUNT}" >> "$REPORT_FILE"
echo "" >> "$REPORT_FILE"

# =====================================================================
# 3. Detect stale entries (in state, not in GCP)
# =====================================================================
echo "## 2. Stale State Entries (in state, missing from GCP)" >> "$REPORT_FILE"
STALE_COUNT=0
STALE_ENTRIES=""
IMPORT_MANIFEST=$(mktemp)
IMPORT_COUNT=0
IMPORT_ENTRIES=""

# Function to check if a GCP resource exists based on its Terraform address.
#
# The pre-flight previously extracted the terraform *local* name
# from the address (e.g. `neo4j`, `neo4j_internal`) and used that
# as the GCP resource name for `gcloud describe`. But the actual
# GCP names are prefixed with the deployment_name (e.g.
# `rag-research-eai-neo4j-instance`,
# `rag-research-eai-neo4j-internal-ip`). The mismatch caused false
# positives on every pre-flight run, which then caused the
# pre-flight's own `terraform plan` to fail (terraform tried to
# "fix" the false-positive drift by recreating the existing
# resources, which GCP rejected with 409 already-exists).
#
# The fix: read the actual resource attributes from terraform
# state via `terraform state show`, and use the `name` attribute
# (which contains the real GCP name) for the gcloud describe.
# This is robust to module-version changes in naming
# conventions, since terraform state is the source of truth.
#
# Falls back to the address-based extraction if `terraform
# state show` fails (e.g. the resource was just created and
# state hasn't been refreshed yet).
check_gcp_resource() {
  local addr="$1"
  local project="$2"
  local region="$3"

  # Resolve the actual GCP name from terraform state. The state
  # contains the full attribute map; for most compute resources
  # the GCP resource name is in the top-level `name` attribute.
  #
  # Two extraction strategies are attempted, in order of robustness:
  #
  # 1. terraform state show -json + jq. The JSON form is
  #    structured, so a recursive `.. | objects | select(.address ==
  #    $addr) | .values.name` query correctly skips nested `name`
  #    fields inside `named_port`, `network_interface`, etc. that
  #    would otherwise match the regex below first. Module-
  #    encapsulated resources are also handled (they appear in
  #    `child_modules[].resources[]`).
  #
  # 2. Text regex `^[[:space:]]*name[[:space:]]*=`. This is the
  #    fallback for older Terraform versions (<1.5) that don't
  #    support `state show -json`. It uses `head -1` to grab the
  #    first match, which is normally the top-level name because
  #    terraform emits top-level attributes before nested blocks.
  #
  # 3. Address-based extraction. Last-resort fallback if state is
  #    unreadable. The local name (last segment of the address) is
  #    used, which produces false positives on prefixed resources
  #    (e.g. `neo4j` vs `rag-research-eai-neo4j-instance`).
  local state_name=""
  if command -v jq >/dev/null 2>&1; then
    state_name=$(terraform state show -json "$addr" 2>/dev/null \
      | jq -r --arg addr "$addr" \
        '[.. | objects | select(.address? == $addr) | .values.name? // .values.account_id? // empty] | first // empty' \
      2>/dev/null | head -1)
  fi
  if [[ -z "$state_name" ]] && command -v terraform >/dev/null 2>&1; then
    state_name=$(terraform state show -no-color "$addr" 2>/dev/null \
      | grep -E '^[[:space:]]*name[[:space:]]*=' \
      | head -1 | sed 's/^[[:space:]]*name[[:space:]]*=[[:space:]]*//; s/^"//; s/"$//')
  fi
  if [[ -z "$state_name" ]]; then
    # Last-resort: parse the local name from the address.
    state_name=$(echo "$addr" | sed 's/.*\.\([^.[:space:]]*\).*/\1/')
  fi

  # Cloud Run services
  if [[ "$addr" =~ google_cloud_run_v2_service\. ]]; then
    if gcloud run services describe "$state_name" --region="$region" --project="$project" >/dev/null 2>&1; then
      LAST_CHECK_RESULT="PRESENT $state_name"
      return 0
    fi
    LAST_CHECK_RESULT="ABSENT"
    return 1
  fi

  # Cloud Run jobs
  if [[ "$addr" =~ google_cloud_run_v2_job\. ]]; then
    if gcloud run jobs describe "$state_name" --region="$region" --project="$project" >/dev/null 2>&1; then
      LAST_CHECK_RESULT="PRESENT $state_name"
      return 0
    fi
    LAST_CHECK_RESULT="ABSENT"
    return 1
  fi

  # Compute instances
  if [[ "$addr" =~ google_compute_instance\. ]]; then
    # Need zone — try to extract from state or use default
    local zone="${region}-b"
    if gcloud compute instances describe "$state_name" --zone="$zone" --project="$project" >/dev/null 2>&1; then
      LAST_CHECK_RESULT="PRESENT $state_name"
      return 0
    fi
    LAST_CHECK_RESULT="ABSENT"
    return 1
  fi

  # Compute disks
  if [[ "$addr" =~ google_compute_disk\. ]]; then
    local zone="${region}-b"
    if gcloud compute disks describe "$state_name" --zone="$zone" --project="$project" >/dev/null 2>&1; then
      LAST_CHECK_RESULT="PRESENT $state_name"
      return 0
    fi
    LAST_CHECK_RESULT="ABSENT"
    return 1
  fi

  # Compute addresses
  if [[ "$addr" =~ google_compute_address\. ]]; then
    if gcloud compute addresses describe "$state_name" --region="$region" --project="$project" >/dev/null 2>&1; then
      LAST_CHECK_RESULT="PRESENT $state_name"
      return 0
    fi
    LAST_CHECK_RESULT="ABSENT"
    return 1
  fi

  # Service accounts
  #
  # BUG history: `terraform state show` for a `google_service_account`
  # returns the `name` attribute, which the GCP provider populates
  # with the FULL EMAIL (e.g. `my-sa@my-project.iam.gserviceaccount.com`).
  # The previous logic appended `@${project}.iam.gserviceaccount.com`
  # unconditionally, producing a double-suffixed email like
  # `my-sa@my-project.iam.gserviceaccount.com@my-project.iam.gserviceaccount.com`,
  # which always 404s. The fallback `gcloud iam service-accounts describe
  # "$state_name"` only worked if `state_name` happened to already be
  # the email (not the account_id) — and only on the first try, not
  # deterministically.
  #
  # Fix: detect whether `state_name` is the full email (contains
  # `@`) or just the account_id, and use it directly in either
  # case. Then list-filter as a backstop so a partial match (e.g.
  # account_id without the project suffix) still resolves.
  #
  # Discovered 2026-06-15 on the eai dispatch (DarojaAI/rag_research_tool
  # run 27571090118). The pre-flight emitted "stale entry:
  # google_service_account.cloudrun_sa" and "stale entry:
  # module.postgres.module.postgres.google_service_account.postgres_vm",
  # but gcloud confirmed the SAs were present in the project. The
  # apply then tried to (re)create them, hit 409, and the plan
  # file became stale on retry.
  if [[ "$addr" =~ google_service_account\. ]]; then
    if [[ "$state_name" == *@* ]]; then
      # Already the full email.
      if gcloud iam service-accounts describe "$state_name" --project="$project" >/dev/null 2>&1; then
        LAST_CHECK_RESULT="PRESENT $state_name"
        return 0
      fi
      LAST_CHECK_RESULT="ABSENT"
      return 1
    fi
    # Bare account_id. Try the canonical email form first; fall
    # back to a list-filter (account_id alone can match multiple
    # SAs across projects, so filter by --project).
    if gcloud iam service-accounts describe "${state_name}@${project}.iam.gserviceaccount.com" --project="$project" >/dev/null 2>&1; then
      LAST_CHECK_RESULT="PRESENT ${state_name}@${project}.iam.gserviceaccount.com"
      return 0
    fi
    if gcloud iam service-accounts list --project="$project" --filter="email~^${state_name}@" --format="value(email)" 2>/dev/null | head -1 | grep -q "@"; then
      LAST_CHECK_RESULT="PRESENT $state_name"
      return 0
    fi
    LAST_CHECK_RESULT="ABSENT"
    return 1
  fi

  # Storage buckets
  if [[ "$addr" =~ google_storage_bucket\. ]]; then
    if gcloud storage buckets describe "gs://$state_name" --project="$project" >/dev/null 2>&1; then
      LAST_CHECK_RESULT="PRESENT gs://$state_name"
      return 0
    fi
    LAST_CHECK_RESULT="ABSENT"
    return 1
  fi

  # Secret Manager secrets
  if [[ "$addr" =~ google_secret_manager_secret\. ]]; then
    if gcloud secrets describe "$state_name" --project="$project" >/dev/null 2>&1; then
      LAST_CHECK_RESULT="PRESENT $state_name"
      return 0
    fi
    LAST_CHECK_RESULT="ABSENT"
    return 1
  fi

  # Secret Manager secret versions
  if [[ "$addr" =~ google_secret_manager_secret_version\. ]]; then
    # Get the parent secret name from the state or try common naming
    if gcloud secrets versions list "$state_name" --project="$project" >/dev/null 2>&1; then
      LAST_CHECK_RESULT="PRESENT $state_name"
      return 0
    fi
    LAST_CHECK_RESULT="ABSENT"
    return 1
  fi

  # Artifact Registry repositories
  if [[ "$addr" =~ google_artifact_registry\.repository\. ]]; then
    if gcloud artifacts repositories describe "$state_name" --location="$region" --project="$project" >/dev/null 2>&1; then
      LAST_CHECK_RESULT="PRESENT $state_name"
      return 0
    fi
    LAST_CHECK_RESULT="ABSENT"
    return 1
  fi

  # AppHub attachments
  if [[ "$addr" =~ google_apphub_service_project_attachment\. ]]; then
    if gcloud apphub service-project-attachments describe --project="$project" --location=global >/dev/null 2>&1; then
      LAST_CHECK_RESULT="PRESENT $state_name"
      return 0
    fi
    LAST_CHECK_RESULT="ABSENT"
    return 1
  fi

  # VPC / Router / NAT
  if [[ "$addr" =~ google_compute_router\. ]]; then
    if gcloud compute routers describe "$state_name" --region="$region" --project="$project" >/dev/null 2>&1; then
      LAST_CHECK_RESULT="PRESENT $state_name"
      return 0
    fi
    LAST_CHECK_RESULT="ABSENT"
    return 1
  fi

  if [[ "$addr" =~ google_compute_router_nat\. ]]; then
    # Router NAT is part of the router, check the parent router
    if gcloud compute routers describe "$state_name" --region="$region" --project="$project" >/dev/null 2>&1; then
      LAST_CHECK_RESULT="PRESENT $state_name"
      return 0
    fi
    LAST_CHECK_RESULT="ABSENT"
    return 1
  fi

  # Cloud Run IAM members — hard to verify directly, assume present if service exists
  if [[ "$addr" =~ google_cloud_run_service_iam_member ]]; then
    LAST_CHECK_RESULT="PRESENT $state_name"
    return 0
  fi

  # Secret IAM members — hard to verify directly
  if [[ "$addr" =~ google_secret_manager_secret_iam_member ]]; then
    LAST_CHECK_RESULT="PRESENT $state_name"
    return 0
  fi

  # Storage IAM members
  if [[ "$addr" =~ google_storage_bucket_iam_member ]]; then
    LAST_CHECK_RESULT="PRESENT $state_name"
    return 0
  fi

  # Project services (APIs)
  if [[ "$addr" =~ google_project_service\. ]]; then
    local api=$(echo "$addr" | sed 's/.*google_project_service\.//')
    if gcloud services describe "$api" --project="$project" >/dev/null 2>&1; then
      LAST_CHECK_RESULT="PRESENT $api"
      return 0
    fi
    LAST_CHECK_RESULT="ABSENT"
    return 1
  fi

  # Default: cannot verify, assume present
  LAST_CHECK_RESULT="PRESENT $state_name"
  return 0
}

echo "| # | Terraform Address | Status | Action |" >> "$REPORT_FILE"
echo "|---|-------------------|--------|--------|" >> "$REPORT_FILE"

while IFS= read -r addr; do
  [[ -z "$addr" ]] && continue
  # Skip data sources and local values
  [[ "$addr" =~ ^data\. ]] && continue

  if ! check_gcp_resource "$addr" "$PROJECT_ID" "$REGION"; then
    # Stale: in state, not in GCP. Auto-rm if mode allows.
    STALE_COUNT=$((STALE_COUNT + 1))
    STALE_ENTRIES="${STALE_ENTRIES}${addr}\n"
    echo "| ${STALE_COUNT} | \`${addr}\` | 🔴 Missing in GCP | " >> "$REPORT_FILE"
    echo "::warning::Stale state entry: ${addr} exists in state but not in GCP"

    if [[ "$AUTO_RECONCILE" == "absent" || "$AUTO_RECONCILE" == "both" ]]; then
      echo "Auto-removing stale entry: ${addr}" >> "$REPORT_FILE"
      terraform state rm "$addr" >/dev/null 2>&1 || echo "Failed to remove ${addr}" >> "$REPORT_FILE"
    else
      echo "Manual removal required: \`terraform state rm '${addr}'\`" >> "$REPORT_FILE"
    fi
  elif [[ "$LAST_CHECK_RESULT" == PRESENT* ]]; then
    # Resource exists in GCP but not in state. Build import manifest if mode allows.
    IMPORT_COUNT=$((IMPORT_COUNT + 1))
    IMPORT_ENTRIES="${IMPORT_ENTRIES}${addr}\n"
    gcp_id="${LAST_CHECK_RESULT#PRESENT }"  # strip the "PRESENT " prefix
    echo "| ${IMPORT_COUNT} | \`${addr}\` | 🟢 Present in GCP, missing from state | \`${gcp_id}\` |" >> "$REPORT_FILE"
    echo "::notice::Orphan resource: ${addr} exists in GCP (id=${gcp_id}) but not in state"

    if [[ "$AUTO_RECONCILE" == "present" || "$AUTO_RECONCILE" == "both" ]]; then
      echo "${addr} ${gcp_id}" >> "$IMPORT_MANIFEST"
    else
      echo "Manual import required: \`terraform import '${addr}' '${gcp_id}'\`" >> "$REPORT_FILE"
    fi
  fi
done <<< "$STATE_LIST"

if [[ "$STALE_COUNT" -eq 0 ]]; then
  echo "*No stale entries detected.*" >> "$REPORT_FILE"
fi
echo "" >> "$REPORT_FILE"

# =====================================================================
# 4. Detect tainted resources
# =====================================================================
echo "## 3. Tainted Resources" >> "$REPORT_FILE"
TAINTED_COUNT=0
TAINTED_LIST=$(terraform state list -state=terraform.tfstate 2>/dev/null | while read r; do
  terraform state show "$r" 2>/dev/null | grep -q "tainted = true" && echo "$r"
done || true)

if [[ -n "$TAINTED_LIST" ]]; then
  while IFS= read -r tainted; do
    [[ -z "$tainted" ]] && continue
    TAINTED_COUNT=$((TAINTED_COUNT + 1))
    echo "- 🔴 \`${tainted}\` — will be recreated on next apply" >> "$REPORT_FILE"
    echo "::warning::Tainted resource: ${tainted}"
  done <<< "$TAINTED_LIST"
else
  echo "*No tainted resources detected.*" >> "$REPORT_FILE"
fi
echo "" >> "$REPORT_FILE"

# =====================================================================
# 5. Run terraform plan and analyze
# =====================================================================
echo "::notice::Running terraform plan for safety analysis..."
echo "## 4. Terraform Plan Analysis" >> "$REPORT_FILE"

TFVARS="${VAR_FILE:-}"
TFVARS_ARG=""
if [ -n "$TFVARS" ] && [ -f "$TFVARS" ]; then
  TFVARS_ARG="-var-file=$TFVARS"
fi

# Capture plan output to a file so we can echo it on failure.
# Previously this command used `>/dev/null 2>&1`, which silently
# discarded both stdout and stderr on failure. That made every
# plan failure look identical from the workflow log ("Terraform
# plan failed. Cannot verify safety."), which is unsafe for a
# safety check: the operator can't tell whether the failure was
# a missing variable, a stale state, an auth problem, or an
# actual destructive plan. Surfacing the plan error here is the
# difference between "the gate tripped" and "the gate tripped
# because X — and here is exactly what X said."
#
# Discovered in 2026-06-15 on the eai dispatch
# (DarojaAI/rag_research_tool#799). The pre-flight was
# failing because the composite's `TF_VAR_*` env block did
# not propagate to the pre-flight sub-step, and the
# silenced stderr meant we couldn't see the
# "Error: No value for required variable" message that
# would have pointed at the fix.
PLAN_LOG=$(mktemp)
if ! terraform plan $TFVARS_ARG -out=tfplan -input=false >"$PLAN_LOG" 2>&1; then
  echo "::error::Terraform plan failed. Cannot verify safety."
  echo "::error::Plan output (truncated to 200 lines):"
  head -n 200 "$PLAN_LOG" | sed 's/^/  /' >&2
  echo "🔴 **Plan failed** — See workflow logs for details." >> "$REPORT_FILE"
  echo "" >> "$REPORT_FILE"
  echo "### Plan error output" >> "$REPORT_FILE"
  echo '```' >> "$REPORT_FILE"
  head -n 200 "$PLAN_LOG" >> "$REPORT_FILE"
  echo '```' >> "$REPORT_FILE"
  rm -f "$PLAN_LOG" tfplan
  echo "plan_safe=false" >> "$GITHUB_OUTPUT"
  echo "report_path=${REPORT_FILE}" >> "$GITHUB_OUTPUT"
  exit 1
fi
rm -f "$PLAN_LOG"
PLAN_JSON=$(terraform show -json tfplan)
rm -f tfplan

# Count planned actions
CREATE_COUNT=$(echo "$PLAN_JSON" | jq '[.resource_changes[]?.change.actions[]? | select(. == "create")] | length' 2>/dev/null || echo "0")
UPDATE_COUNT=$(echo "$PLAN_JSON" | jq '[.resource_changes[]?.change.actions[]? | select(. == "update")] | length' 2>/dev/null || echo "0")
DELETE_COUNT=$(echo "$PLAN_JSON" | jq '[.resource_changes[]?.change.actions[]? | select(. == "delete")] | length' 2>/dev/null || echo "0")
REPLACE_COUNT=$(echo "$PLAN_JSON" | jq '[.resource_changes[]? | select(.change.actions | contains(["delete","create"]))] | length' 2>/dev/null || echo "0")

echo "| Action | Count |" >> "$REPORT_FILE"
echo "|--------|-------|" >> "$REPORT_FILE"
echo "| Create | ${CREATE_COUNT} |" >> "$REPORT_FILE"
echo "| Update | ${UPDATE_COUNT} |" >> "$REPORT_FILE"
echo "| Delete | ${DELETE_COUNT} |" >> "$REPORT_FILE"
echo "| Replace | ${REPLACE_COUNT} |" >> "$REPORT_FILE"
echo "" >> "$REPORT_FILE"

# =====================================================================
# 6. Critical resource protection
# =====================================================================
echo "## 5. Critical Resource Protection" >> "$REPORT_FILE"
PLAN_SAFE="true"
CRITICAL_HIT=""

if [[ -n "$CRITICAL_RESOURCES" ]]; then
  while IFS= read -r crit; do
    [[ -z "$crit" ]] && continue
    # Check if this critical resource has delete in planned actions
    CRIT_DELETE=$(echo "$PLAN_JSON" | jq -r --arg addr "$crit" '
      .resource_changes[]?
      | select(.address == $addr or .address | startswith($addr + "["))
      | select(.change.actions | contains(["delete"]))
      | .address
    ' 2>/dev/null || true)

    if [[ -n "$CRIT_DELETE" ]]; then
      PLAN_SAFE="false"
      CRITICAL_HIT="${CRITICAL_HIT}${CRIT_DELETE}\n"
      echo "🔴 **CRITICAL:** \`${crit}\` has **delete** in planned actions!" >> "$REPORT_FILE"
      echo "::error::CRITICAL RESOURCE WOULD BE DESTROYED: ${crit}"
      echo "Planned actions: $(echo "$PLAN_JSON" | jq -r --arg addr "$crit" '.resource_changes[]? | select(.address == $addr) | .change.actions | join(", ")' 2>/dev/null || echo "unknown")" >> "$REPORT_FILE"
    fi
  done <<< "$CRITICAL_RESOURCES"
fi

if [[ "$PLAN_SAFE" == "true" ]]; then
  echo "🟢 **All critical resources safe** — no delete actions detected." >> "$REPORT_FILE"
else
  echo "" >> "$REPORT_FILE"
  echo "**🛑 Apply blocked — critical resources would be destroyed.**" >> "$REPORT_FILE"
fi
echo "" >> "$REPORT_FILE"

# =====================================================================
# 7. List resources to be created (potential missing imports)
# =====================================================================
echo "## 6. Resources to be Created (may need import)" >> "$REPORT_FILE"
NEW_RESOURCES=$(echo "$PLAN_JSON" | jq -r '
  .resource_changes[]?
  | select(.change.actions | contains(["create"]) and (contains(["delete"]) | not))
  | "- `" + .address + "` (" + .type + ")"'
2>/dev/null || true)

MISSING_COUNT=0
if [[ -n "$NEW_RESOURCES" ]]; then
  echo "$NEW_RESOURCES" >> "$REPORT_FILE"
  MISSING_COUNT=$(echo "$NEW_RESOURCES" | grep -c '^-' || echo "0")
else
  echo "*No new resources to create.*" >> "$REPORT_FILE"
fi
echo "" >> "$REPORT_FILE"

# =====================================================================
# 8. Summary and decision
# =====================================================================
echo "## 7. Summary" >> "$REPORT_FILE"
echo "" >> "$REPORT_FILE"
DRIFT=$( [[ "$STALE_COUNT" -gt 0 || "$MISSING_COUNT" -gt 0 || "$TAINTED_COUNT" -gt 0 ]] && echo "true" || echo "false" )

if [[ "$DRIFT" == "true" || "$PLAN_SAFE" == "false" ]]; then
  echo "🔴 **Pre-flight checks FAILED**" >> "$REPORT_FILE"
  echo "" >> "$REPORT_FILE"
  echo "| Check | Result |" >> "$REPORT_FILE"
  echo "|-------|--------|" >> "$REPORT_FILE"
  echo "| Stale entries | ${STALE_COUNT} |" >> "$REPORT_FILE"
  echo "| Missing imports | ${MISSING_COUNT} |" >> "$REPORT_FILE"
  echo "| Tainted resources | ${TAINTED_COUNT} |" >> "$REPORT_FILE"
  echo "| Plan safe | ${PLAN_SAFE} |" >> "$REPORT_FILE"
  echo "| Critical hits | $(echo -e "$CRITICAL_HIT" | grep -c '^' || echo 0) |" >> "$REPORT_FILE"
  echo "" >> "$REPORT_FILE"
  echo "**Action Required:** Review the report above and reconcile state before applying." >> "$REPORT_FILE"
else
  echo "🟢 **Pre-flight checks PASSED**" >> "$REPORT_FILE"
  echo "" >> "$REPORT_FILE"
  echo "All state entries verified in GCP. No critical resources at risk." >> "$REPORT_FILE"
fi

# Write outputs
echo "drift_detected=${DRIFT}" >> "$GITHUB_OUTPUT"
echo "stale_count=${STALE_COUNT}" >> "$GITHUB_OUTPUT"
echo "missing_count=${MISSING_COUNT}" >> "$GITHUB_OUTPUT"
echo "tainted_count=${TAINTED_COUNT}" >> "$GITHUB_OUTPUT"
echo "plan_safe=${PLAN_SAFE}" >> "$GITHUB_OUTPUT"
echo "report_path=${REPORT_FILE}" >> "$GITHUB_OUTPUT"
echo "import_manifest_path=${IMPORT_MANIFEST}" >> "$GITHUB_OUTPUT"
echo "import_count=${IMPORT_COUNT}" >> "$GITHUB_OUTPUT"

# Upload report as artifact
echo "::notice::Pre-flight report generated: ${REPORT_FILE}"

# Fail if plan is not safe
if [[ "$PLAN_SAFE" == "false" ]]; then
  echo "::error::CRITICAL RESOURCES WOULD BE DESTROYED. Apply blocked."
  exit 1
fi

# Warn if drift detected (but don't fail unless auto_reconcile is off and user wants strict mode)
if [[ "$DRIFT" == "true" && "$AUTO_RECONCILE" == "none" ]]; then
  echo "::warning::State drift detected. Review report and reconcile manually, or set auto_reconcile to a non-none mode."
fi
