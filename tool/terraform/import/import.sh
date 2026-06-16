#!/usr/bin/env bash
set -uo pipefail

TERRAFORM_DIR="${TERRAFORM_DIR:-.}"
MANIFEST_PATH="${MANIFEST_PATH:-}"
FAIL_ON_ERROR="${FAIL_ON_ERROR:-true}"

if [[ -z "$MANIFEST_PATH" ]]; then
  echo "::error::manifest_path is required"
  exit 1
fi

if [[ ! -f "$MANIFEST_PATH" ]]; then
  echo "::error::manifest not found: $MANIFEST_PATH"
  exit 1
fi

cd "$TERRAFORM_DIR" || {
  echo "::error::cannot cd to $TERRAFORM_DIR"
  exit 1
}

# Strip CR (in case manifest was written on Windows) and skip comments/blank lines
MANIFEST_LINES=$(grep -v -E '^\s*(#|$)' "$MANIFEST_PATH" | sed 's/\r$//' || true)
TOTAL=$(echo -n "$MANIFEST_LINES" | grep -c . || true)

if [[ "$TOTAL" -eq 0 ]]; then
  echo "::notice::Manifest is empty (or only comments). Nothing to import."
  echo "imported_count=0" >> "$GITHUB_OUTPUT"
  echo "failed_count=0" >> "$GITHUB_OUTPUT"
  RESULTS=$(mktemp)
  echo "status,address,gcp_id,error" > "$RESULTS"
  echo "import_results_path=$RESULTS" >> "$GITHUB_OUTPUT"
  exit 0
fi

echo "::notice::Importing $TOTAL resource(s) from $MANIFEST_PATH into state..."

RESULTS=$(mktemp)
echo "status,address,gcp_id,error" > "$RESULTS"
IMPORTED=0
FAILED=0

while IFS= read -r line; do
  # Split on first whitespace (gcp_id may contain spaces in theory; for GCP, no)
  addr=$(echo "$line" | awk '{print $1}')
  gcp_id=$(echo "$line" | awk '{$1=""; sub(/^ /, ""); print}')

  if [[ -z "$addr" || -z "$gcp_id" ]]; then
    echo "::warning::Skipping malformed manifest line: $line"
    continue
  fi

  echo "::group::Importing $addr (gcp_id=$gcp_id)"
  if terraform import "$addr" "$gcp_id" 2>import_err.log; then
    echo "::notice::Imported $addr"
    echo "imported,$addr,$gcp_id," >> "$RESULTS"
    IMPORTED=$((IMPORTED + 1))
  else
    EXIT_CODE=$?
    ERR_MSG=$(cat import_err.log 2>/dev/null | head -3 | tr '\n' ' ' | sed 's/,/;/g' | cut -c1-200)
    echo "::error::Failed to import $addr (gcp_id=$gcp_id): $ERR_MSG"
    echo "failed,$addr,$gcp_id,$ERR_MSG" >> "$RESULTS"
    FAILED=$((FAILED + 1))
  fi
  rm -f import_err.log
  echo "::endgroup::"
done <<< "$MANIFEST_LINES"

echo "imported_count=$IMPORTED" >> "$GITHUB_OUTPUT"
echo "failed_count=$FAILED" >> "$GITHUB_OUTPUT"
echo "import_results_path=$RESULTS" >> "$GITHUB_OUTPUT"

echo "::notice::Imported $IMPORTED, failed $FAILED, total $TOTAL."

if [[ "$FAILED" -gt 0 && "$FAIL_ON_ERROR" == "true" ]]; then
  exit 1
fi
exit 0
