#!/usr/bin/env bash
#
# verify-actions-policy.sh
#
# CI-guard that detects drift/removal of the repository Actions policy which
# allows `pull_request_target` for the dependabot auto-merge workflow
# (`.github/workflows/dependabot-auto-merge.yml`).
#
# Background: on 2026-12-02 GitHub began enforcing that `pull_request_target`
# workflows in PUBLIC repositories are refused at startup unless an Actions
# event policy explicitly allows the event. This repo is public. When that
# policy is missing, every dependabot auto-merge run dies with
# `startup_failure` (zero jobs) and PRs silently stop auto-merging — with NO CI
# signal. This guard makes that outage impossible to miss.
#
# This script is the verification side; the intended policy is the SINGLE
# SOURCE OF TRUTH defined in apply-actions-policy.sh (this script parses the
# expected policy out of that script's `<<JSON` heredoc, so it cannot itself
# drift). It compares the live policy against the expected one and exits
# non-zero on any drift.
#
# Invariant enforced (the guard):
#   - a policy whose workflow_path.include covers "*/dependabot-auto-merge.yml"
#     must exist;
#   - its `enforcement` must equal the expected enforcement ("active");
#   - every workflow_path.include pattern from the expected policy must still be
#     present (so the target workflow remains covered);
#   - every event in the expected restrict_action_events.allowed_events (in
#     particular `pull_request_target`) must still be present in the live
#     allowed_events. Membership is checked (not exact-set equality) so a live
#     list that GitHub later extends with a NEW event enum value does not
#     false-positive.
#
# Usage:
#   BRANCH_PROTECTION_PAT_CONFIGURED=true GITHUB_EVENT_NAME=workflow_dispatch \
#     GITHUB_TOKEN=<token> .github/scripts/verify-actions-policy.sh [owner/repo]
#
# Test mode (no network): feed a canned live-policy detail JSON on stdin to
# exercise the comparison logic. Example:
#   echo '{"enforcement":"active","conditions":{"workflow_path":{"include":["*/dependabot-auto-merge.yml"],"exclude":[]}},"rules":[{"type":"restrict_action_events","parameters":{"allowed_events":["pull_request_target","workflow_dispatch"]}}]}' \
#     | .github/scripts/verify-actions-policy.sh --test
#
# Requires: gh (authenticated with "Administration" read on the repo), jq.
#
# Exit codes:
#   0 - live policy satisfies the guard
#   1 - guard violated (policy missing / mismatched) or a hard error
#   2 - could not read live policies (missing/insufficient token)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
APPLY_SCRIPT="$REPO_ROOT/.github/scripts/apply-actions-policy.sh"
EXPECTED_INCLUDE='*/dependabot-auto-merge.yml'

TEST_MODE=0
if [[ "${1:-}" == "--test" ]]; then
  TEST_MODE=1
  shift || true
fi

if [[ ! -f "$APPLY_SCRIPT" ]]; then
  echo "error: cannot find $APPLY_SCRIPT (expected policy source)" >&2
  exit 1
fi

# On a scheduled run without the admin PAT configured, we cannot read live
# policies; exit 0 ("skip") so a missing secret doesn't turn the weekly run red.
# Manual/workflow_dispatch runs always proceed so the need for the secret is
# visible. (The workflow passes this via env; env, unlike `if:` conditions,
# supports the secrets context.)
if [[ "${BRANCH_PROTECTION_PAT_CONFIGURED:-false}" == "false" && "${GITHUB_EVENT_NAME:-}" == "schedule" ]]; then
  echo "SKIP: BRANCH_PROTECTION_PAT not configured; skipping scheduled verification."
  echo "Configure the BRANCH_PROTECTION_PAT secret (PAT with Administration scope on the repo) to enable the weekly check."
  exit 0
fi

# --- Determine target repo ---------------------------------------------------
REPO="${1:-}"
if [[ $TEST_MODE -eq 1 ]]; then
  REPO="${REPO:-test/repo}"
elif [[ -z "$REPO" ]]; then
  REPO="$(gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null || echo '')"
  if [[ -z "$REPO" ]]; then
    echo "error: could not determine repo; pass owner/repo as first arg" >&2
    exit 1
  fi
fi

# --- Extract the expected policy from apply-actions-policy.sh -----------------
# The expected policy is the JSON heredoc piped to `gh api --input - <<JSON`.
# Parse the block between the `--input - <<JSON` line and the terminating `JSON`
# line. This keeps apply-actions-policy.sh as the single source of truth.
EXPECTED_JSON="$(awk '
  /^[[:space:]]*--input - <<JSON/ { in_json=1; next }
  in_json && /^JSON\s*$/ { exit }
  in_json { print }
' "$APPLY_SCRIPT")"

if [[ -z "$EXPECTED_JSON" ]]; then
  echo "error: could not extract the expected policy JSON from $APPLY_SCRIPT" >&2
  exit 1
fi

if ! echo "$EXPECTED_JSON" | jq . >/dev/null 2>&1; then
  echo "error: expected policy JSON extracted from $APPLY_SCRIPT is not valid JSON:" >&2
  echo "$EXPECTED_JSON" >&2
  exit 1
fi

# --- Fetch the live policy detail ---------------------------------------------
if [[ $TEST_MODE -eq 1 ]]; then
  LIVE_DETAIL="$(cat)"
  if [[ -z "$LIVE_DETAIL" ]]; then echo "error: test mode expects live policy detail JSON on stdin" >&2; exit 1; fi
else
  set +e
  LIST_JSON="$(gh api "repos/$REPO/actions/policies" --paginate 2>/tmp/vap_list_err)"
  LIST_RC=$?
  set -e
  if [[ $LIST_RC -ne 0 ]]; then
    echo "error: could not list Actions policies for $REPO (gh rc=$LIST_RC)." >&2
    cat /tmp/vap_list_err >&2
    echo "This job needs a token with Administration (read) access to the repo." >&2
    echo "Provide it via the BRANCH_PROTECTION_PAT secret (gh CLI reads \$GITHUB_TOKEN)." >&2
    exit 2
  fi

  IDS="$(echo "$LIST_JSON" | jq -r '.policies[]? | .id')"
  LIVE_DETAIL=""
  for id in $IDS; do
    set +e
    DETAIL="$(gh api "repos/$REPO/actions/policies/$id" 2>/dev/null)"
    set -e
    if echo "$DETAIL" | jq -e --arg inc "$EXPECTED_INCLUDE" \
        '.conditions.workflow_path.include | index($inc)' >/dev/null 2>&1; then
      LIVE_DETAIL="$DETAIL"
      break
    fi
  done

  if [[ -z "$LIVE_DETAIL" ]]; then
    echo "GUARD VIOLATION: no Actions policy currently targets $EXPECTED_INCLUDE." >&2
    echo "The dependabot auto-merge workflow's 'pull_request_target' trigger is therefore BLOCKED" >&2
    echo "by GitHub's default policy (see the 2026-12-02 outage). Restore it with:" >&2
    echo "  .github/scripts/apply-actions-policy.sh $REPO" >&2
    exit 1
  fi
fi

# --- Compare expected vs live (normalized via jq) -----------------------------
# Guard invariant: enforcement matches, the target workflow stays covered, and
# every expected allowed event (pull_request_target, workflow_dispatch) is still
# present in the live allowed_events. Membership (not set-equality) is used for
# events so GitHub adding a new event enum value in future does not false-flag.
EXPECTED_ENF="$(echo "$EXPECTED_JSON" | jq -r '.enforcement')"
EXPECTED_INCLUDES="$(echo "$EXPECTED_JSON" | jq -c '.conditions.workflow_path.include | sort')"
EXPECTED_EVENTS="$(echo "$EXPECTED_JSON" | jq -c '[.rules[]? | select(.type=="restrict_action_events") | .parameters.allowed_events[]] | sort')"

LIVE_ENF="$(echo "$LIVE_DETAIL" | jq -r '.enforcement')"
LIVE_INCLUDES="$(echo "$LIVE_DETAIL" | jq -c '.conditions.workflow_path.include | sort')"
LIVE_EVENTS="$(echo "$LIVE_DETAIL" | jq -c '[.rules[]? | select(.type=="restrict_action_events") | .parameters.allowed_events[]] | sort')"

echo "Expected policy (from apply-actions-policy.sh):"
echo "  enforcement: $EXPECTED_ENF"
echo "  workflow_path.include: $EXPECTED_INCLUDES"
echo "  allowed_events: $EXPECTED_EVENTS"
echo
echo "Live policy (from GitHub API):"
echo "  enforcement: $LIVE_ENF"
echo "  workflow_path.include: $LIVE_INCLUDES"
echo "  allowed_events: $LIVE_EVENTS"
echo

# 1) enforcement
if [[ "$LIVE_ENF" != "$EXPECTED_ENF" ]]; then
  echo "GUARD VIOLATION: enforcement is '$LIVE_ENF', expected '$EXPECTED_ENF'." >&2
  echo "  Restore with: .github/scripts/apply-actions-policy.sh $REPO" >&2
  exit 1
fi

# 2) target workflow still covered (every expected include still present)
EXPECTED_INC_ARR="$(echo "$EXPECTED_JSON" | jq -c '.conditions.workflow_path.include')"
for inc in $(echo "$EXPECTED_INC_ARR" | jq -r '.[]'); do
  if ! echo "$LIVE_DETAIL" | jq -e --arg inc "$inc" '.conditions.workflow_path.include | index($inc)' >/dev/null 2>&1; then
    echo "GUARD VIOLATION: live policy no longer covers '$inc'." >&2
    echo "  Restore with: .github/scripts/apply-actions-policy.sh $REPO" >&2
    exit 1
  fi
done

# 3) every expected allowed event still present (esp. pull_request_target)
for ev in $(echo "$EXPECTED_JSON" | jq -c '[.rules[]? | select(.type=="restrict_action_events") | .parameters.allowed_events[]]' | jq -r '.[]'); do
  if ! echo "$LIVE_EVENTS" | jq -e --arg ev "$ev" 'index($ev)' >/dev/null 2>&1; then
    echo "GUARD VIOLATION: live policy no longer allows event '$ev'." >&2
    echo "  This event triggers the dependabot auto-merge workflow; without it the" >&2
    echo "  trigger is blocked by GitHub's default policy. Restore with:" >&2
    echo "  .github/scripts/apply-actions-policy.sh $REPO" >&2
    exit 1
  fi
done

echo "OK: the Actions policy guarding 'pull_request_target' for the dependabot auto-merge workflow is intact."
echo "  target: $REPO ($EXPECTED_INCLUDE)"
exit 0