#!/usr/bin/env bash
#
# apply-actions-policy.sh
#
# Idempotently reconciles the repository Actions policy that allows
# `pull_request_target` for the dependabot auto-merge workflow (the 2026-12-02
# outage where GitHub's default policy silently blocked `pull_request_target`
# in public repos, causing dependabot PRs to never auto-merge).
#
# GitHub began enforcing (2026-12-02) that `pull_request_target` workflows in
# PUBLIC repositories are refused at startup unless an Actions event policy
# explicitly allows the event. This repo is public and uses
# `.github/workflows/dependabot-auto-merge.yml` (triggered on
# `pull_request_target` + `workflow_dispatch`). If that policy is removed or
# degraded, every dependabot auto-merge run dies with `startup_failure` and PRs
# silently stop auto-merging.
#
# This script is the SINGLE SOURCE OF TRUTH for the intended policy. It creates
# the policy if missing, or updates it in place if present (idempotent, safe to
# re-run). The verify script
# (.github/scripts/verify-actions-policy.sh) parses the expected policy out of
# this script's heredoc (the `<<JSON` payload below) and compares it against the
# live policy, so the guard cannot itself drift.
#
# Security note: the policy is scoped to ONLY the dependabot-auto-merge.yml
# workflow and allow-lists ONLY the two events that workflow actually uses
# (`pull_request_target` for the real trigger, `workflow_dispatch` for the
# documented manual rescue path). Least privilege: re-enables the one blocked
# trigger for exactly one workflow without widening event access elsewhere.
#
# Usage:
#   .github/scripts/apply-actions-policy.sh [owner/repo]
#
# Requires: gh (authenticated with "Administration" write on the repo), jq.
set -euo pipefail

REPO="${1:-$(gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null || echo '')}"
if [[ -z "$REPO" ]]; then
  echo "error: could not determine repo; pass owner/repo as first arg" >&2
  exit 1
fi

# The workflow-path include pattern this policy must target (must match the
# `include` array in the payload below).
EXPECTED_INCLUDE='*/dependabot-auto-merge.yml'

# --- Find any existing policy targeting the workflow ------------------------
# Policies are listed with only summary fields (no conditions), so we GET each
# and match on its conditions.workflow_path.include.
set +e
LIST_JSON="$(gh api "repos/$REPO/actions/policies" --paginate 2>/tmp/apa_list_err)"
LIST_RC=$?
set -e
if [[ $LIST_RC -ne 0 ]]; then
  echo "error: could not list Actions policies for $REPO." >&2
  cat /tmp/apa_list_err >&2
  echo "This needs a token with Administration (write) access to the repo." >&2
  exit 1
fi

IDS="$(echo "$LIST_JSON" | jq -r '.policies[]? | .id')"

TARGET_ID=""
for id in $IDS; do
  set +e
  DETAIL="$(gh api "repos/$REPO/actions/policies/$id" 2>/dev/null)"
  set -e
  if echo "$DETAIL" | jq -e --arg inc "$EXPECTED_INCLUDE" \
      '.conditions.workflow_path.include | index($inc)' >/dev/null 2>&1; then
    TARGET_ID="$id"
    break
  fi
done

# The intended policy. `--input - <<JSON` marks the heredoc that
# verify-actions-policy.sh parses as the expected policy (single source of
# truth). Keep the payload valid JSON.
apply_policy() {
  gh api \
    --method "$1" \
    -H "Accept: application/vnd.github+json" \
    "repos/$REPO/actions/policies${2:-}" \
    --input - <<JSON
{
  "name": "Dependabot Auto Merge",
  "enforcement": "active",
  "conditions": {
    "workflow_path": {
      "include": ["*/dependabot-auto-merge.yml"],
      "exclude": []
    }
  },
  "rules": [
    {
      "type": "restrict_action_events",
      "parameters": {
        "allowed_events": ["pull_request_target", "workflow_dispatch"]
      }
    }
  ]
}
JSON
}

if [[ -z "$TARGET_ID" ]]; then
  echo "No existing Actions policy targets $EXPECTED_INCLUDE. Creating..."
  RESULT="$(apply_policy POST)"
  TARGET_ID="$(echo "$RESULT" | jq -r '.id')"
  echo "Created policy id $TARGET_ID."
else
  echo "Existing policy id $TARGET_ID targets $EXPECTED_INCLUDE. Updating..."
  RESULT="$(apply_policy PUT "/$TARGET_ID")"
  echo "Updated policy id $TARGET_ID."
fi

echo "--- current policy summary ---"
gh api "repos/$REPO/actions/policies/$TARGET_ID" --jq \
  '{id, name, enforcement, include: .conditions.workflow_path.include, restrict_action_events_allowed: ([.rules[]? | select(.type=="restrict_action_events") | .parameters.allowed_events[]] | sort)}'