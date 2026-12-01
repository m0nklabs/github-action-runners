#!/usr/bin/env bash
#
# run-gc.sh — safe cleanup of completed GitHub Actions workflow runs and their
# artifacts.
#
# The host side is bin/runner-gc.sh (disk on this machine). This is the GitHub
# side: completed workflow runs carry logs, artifacts carry blob storage. Both
# count toward the quota and slow the API down. This is a DRY RUN by default:
# it only reports. With --apply it actually deletes.
#
# SAFETY MODEL (in this order):
#   1. status=completed only. queued/in_progress/waiting/requested are never
#      touched, even when they are old.
#   2. TWO independent gates: an age threshold (--days, default 14) AND
#      keep-last-N per workflow (--keep-last, default 20). A run has to fail both
#      to qualify, so recent history for debugging always survives.
#   3. Artifacts are deleted before runs, but only for runs that are themselves
#      being deleted. Artifacts of a kept run are left alone: keep-last protects
#      the whole run, artifacts included — deleting them would keep the log while
#      gutting the debugging history that the gate exists to preserve. Artifacts
#      whose run cannot be resolved are left to GitHub. Eligibility comes from the
#      owning run, never from the artifact's own timestamp: a re-run can attach
#      fresh artifacts to an old run and the run delete would take them anyway, so
#      an age filter would hide bytes this pass actually destroys. The inventory is
#      fetched completely BEFORE anything is mutated: deleting while paging an
#      offset list shifts records backwards and silently skips them.
#      They are deleted explicitly instead of trusting the run cascade, which is
#      asynchronous (MEASURED 2026-12-01: 20s after deleting 4 runs, 3 of their
#      artifacts were still listed and already had workflow_run.id nulled, and
#      they cleared minutes later). Explicit deletes keep the byte accounting
#      truthful and the pass resumable.
#      A run's artifacts and the run itself are deleted back to back, per run: the
#      window in which a rerun could attach artifacts this pass never inventoried
#      is then one API round-trip instead of a whole repo-wide pass, and it costs
#      no extra call.
#   4. Every delete is idempotent: 404 means it is already gone, not an error.
#   5. No silent degradation. If a repo's run listing fails, that whole repo is
#      skipped (never delete on a half picture) and the outcome is red with the
#      error line. A failed delete is red too. Hitting the page cap is treated
#      differently on purpose, because the two cases are not the same thing:
#        - a capped RUN list is a clean prefix of a newest-first sequence, so the
#          eligible runs in it are genuinely eligible. Deleting them is safe, the
#          pass is labelled PARTIAL and the next night continues. Failing closed
#          here would mean a >30k-run repo is never cleaned and alarms red every
#          night, which is worse than making progress.
#        - a capped ARTIFACT list is an inventory that cannot account for what a
#          run delete would cascade, so it fails the repo closed.
#      The token's `workflow` scope is verified up front: listing works without
#      it, so a missing scope would otherwise surface as a 403 mid-pass. A probe
#      that cannot read the scopes counts as unverified — never as a pass.
#   6. Scope: m0nklabs repos only. --personal adds the m0nk111 repos. --repo
#      limits to the given repo(s). No third-party forks. This is enforced as a
#      hard gate over the whole resolved repo list (and over ORG/PERSONAL) before
#      a single delete happens, so a foreign --repo or an ORG override cannot
#      redirect the cleanup at someone else's repositories.
#
# API NOTE (measured 2026-12-01): a FILTERED listing
# (/actions/runs?created=<date) silently truncates at 2500 results — total_count
# reports 2500 and the page past 2500 is empty, even for a repo with 6500 runs.
# Note also that created=<date> is inclusive of that whole day, not a midnight
# cutoff. This script therefore pages UNFILTERED (newest first) and filters
# client-side.
#
# RATE LIMIT NOTE: every delete is one core API call against a 5000/hour budget,
# so a single pass can never clear 14k runs. --max-deletes (default 1000) bounds
# a pass and the script reports what is left for the next one. That is
# deliberate: a bounded, resumable pass is safer than a run that dies halfway on
# a 403. The backlog shrinks over several nights; repos are handled in listing
# order (use --repo to target specific ones).
#
# A run delete now costs up to four calls: status, artifact inventory, a final
# status check, and the delete itself (an artifact delete costs two: status and
# delete). Hence the default budget of 1000 deletes: 4 x 1000 plus the listing
# stays inside the hourly allowance with room to spare. Exact accounting costs
# calls, and the honest way to pay for it is a smaller pass, not a pass that
# trips the limit.
#
# BYTES: artifacts expose size_in_bytes and those are summed exactly. The API
# exposes no log size for a run, so runs are reported as counts only — no
# invented bytes.
#
# Requires: gh (authenticated; a token with `workflow` scope for the deletes)
# and jq.
#
# Usage:
#   bin/run-gc.sh                          # dry run over the whole org
#   bin/run-gc.sh --apply                  # actually clean up (bounded)
#   bin/run-gc.sh --repo m0nklabs/oelala   # a single repo
#   bin/run-gc.sh --days 30 --keep-last 5  # stricter
#
set -euo pipefail

ORG=${ORG:-m0nklabs}
PERSONAL=${PERSONAL:-m0nk111}
APPLY=0
DAYS=${RUN_GC_DAYS:-14}
KEEP_LAST=${RUN_GC_KEEP_LAST:-20}
MAX_DELETES=${RUN_GC_MAX_DELETES:-1000}
INCLUDE_PERSONAL=0
MAX_PAGES=${RUN_GC_MAX_PAGES:-300}
REPOS=()

usage() {
  awk 'NR > 1 { if ($0 ~ /^#/) { sub(/^# ?/, ""); print } else { exit } }' "${BASH_SOURCE[0]}"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1 ;;
    --days) DAYS=${2:?--days needs a value}; shift ;;
    --keep-last) KEEP_LAST=${2:?--keep-last needs a value}; shift ;;
    --max-deletes) MAX_DELETES=${2:?--max-deletes needs a value}; shift ;;
    --repo) REPOS+=("${2:?--repo needs owner/name}"); shift ;;
    --personal) INCLUDE_PERSONAL=1 ;;
    --help|-h) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

# Validate and normalize a numeric setting. Leading zeros are stripped as TEXT,
# never with arithmetic: `08` would be read as octal, and an absurd value wraps to
# 0 in bash arithmetic — which would silently disable a safety gate (`--keep-last
# 18446744073709551616` becoming 0 deletes what the window should protect). An
# explicit upper bound keeps every value inside both representations.
# Sets SANITIZED instead of printing, so `exit` here is not swallowed by a subshell.
SANITIZED=""
sanitize_int() {  # sanitize_int <option name> <value> <max>
  local name=$1 val=$2 max=$3
  case "$val" in
    ''|*[!0-9]*) echo "${name} must be a non-negative integer" >&2; exit 2 ;;
  esac
  while [ "${#val}" -gt 1 ] && [ "${val#0}" != "$val" ]; do val=${val#0}; done
  if [ "${#val}" -gt 9 ] || [ "$val" -gt "$max" ]; then
    echo "${name} is out of range (0..${max})" >&2; exit 2
  fi
  SANITIZED=$val
}
sanitize_int "--days" "$DAYS" 100000;            DAYS=$SANITIZED
sanitize_int "--keep-last" "$KEEP_LAST" 1000000; KEEP_LAST=$SANITIZED
sanitize_int "--max-deletes" "$MAX_DELETES" 1000000; MAX_DELETES=$SANITIZED
sanitize_int "RUN_GC_MAX_PAGES" "$MAX_PAGES" 100000; MAX_PAGES=$SANITIZED
# A zero page bound would skip every listing loop and report a clean pass having
# inspected nothing.
[ "$MAX_PAGES" -ge 1 ] || { echo "RUN_GC_MAX_PAGES must be >= 1" >&2; exit 2; }

command -v gh >/dev/null 2>&1 || { echo "gh CLI not found" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "jq not found" >&2; exit 2; }

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

CUTOFF=$(date -u -d "${DAYS} days ago" +%Y-%m-%dT%H:%M:%SZ)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

RUNS_TSV="$TMP/runs.tsv"
CAND_IDS="$TMP/cand.tsv"
ARTS_TSV="$TMP/arts.tsv"
ARTS_ELIGIBLE="$TMP/arts-eligible.tsv"
RED=0
DELETES=0                   # delete calls used (budget)
STAT_RUNS=0
STAT_ARTIFACTS=0
STAT_BYTES=0
LEFT_RUNS=0                 # candidates the budget did not reach
LEFT_DEFERRED=0            # runs deferred: stale status, failed artifact delete, or leftovers
PARTIAL_REPOS=0             # repos whose run list was capped by MAX_PAGES
CHECK_CALLS=0               # status revalidation calls (they count against the API budget too)
declare -A RUN_DONE_CACHE   # "<repo>/<run id>" -> no (only negatives are cached)
declare -A ART_OF_RUN       # "<run id>" -> its eligible artifacts, deleted right before it

# Candidate rule, shared by the paging loop (to know when it has collected
# enough) and the deletion pass: dedupe by run id, keep the newest KEEP_LAST per
# workflow, then require status=completed AND an age below the cutoff.
# Prints the number of candidates; the list lands in $CAND_IDS.
compute_candidates() {
  : > "$CAND_IDS"
  awk -F'\t' -v keep="$KEEP_LAST" -v cutoff="$CUTOFF" -v cand="$CAND_IDS" '
    {
      # A run can repeat across offset-paginated pages when a new run is pushed
      # in between. Counting it twice would push a protected run out of its
      # keep-last window, so count each run id once.
      if (seen_id[$1]++) next
      seen[$2]++
      if (seen[$2] <= keep) next       # keep-last gate
      if ($4 != "completed") next      # never touch a run that is still going
      if ($3 >= cutoff) next           # age gate (ISO comparison)
      print $1 "\t" $3 >> cand
    }
  ' "$RUNS_TSV"
  wc -l < "$CAND_IDS" | tr -d ' '
}

# Fresh status check, cached per run. Enumeration and deletion are separate API
# calls, so a candidate can be re-run in between: its id stays in the candidate
# set while its status becomes queued/in_progress. Deleting such a run's artifacts
# would destroy uploads from the attempt running right now, and deleting the run
# itself would either fail or kill work in flight. Revalidate immediately before
# each touch and skip anything that is no longer `completed`.
run_still_completed() {  # run_still_completed <repo> <run id>
  # Declared one per line: `local a=$1 b=$a` expands every argument BEFORE
  # assigning any of them, so b would read the caller's global instead of $1.
  local repo=$1
  local rid=$2
  local key="${repo}/${rid}"
  local st
  # Revalidation exists to protect a DELETE. A dry run deletes nothing, so paying
  # one API call per candidate (thousands across the org) would be pure waste.
  [ "$APPLY" -eq 1 ] || return 0
  # Only NEGATIVE results are cached. A run we skipped cannot become deletable
  # within this pass, so re-polling it per artifact would just burn calls. A run
  # we are about to delete can be re-run at ANY moment though, so every positive
  # decision is re-fetched: caching `yes` would let a rerun that starts between
  # two artifact deletions slip through on the stale value.
  [ "${RUN_DONE_CACHE[$key]:-}" = "no" ] && return 1
  CHECK_CALLS=$((CHECK_CALLS + 1))
  local raw
  if ! raw=$(gh api "/repos/${repo}/actions/runs/${rid}" 2>&1); then
    case "$raw" in
      # Already gone: that is the end state we want, not a fault.
      *"HTTP 404"*|*"Not Found"*)
        RUN_DONE_CACHE[$key]=no
        log "  skip: run ${rid} no longer exists"
        return 1 ;;
    esac
    # Any other failure (403, 5xx, auth) is NOT "cannot confirm, so proceed": the
    # run is skipped and the pass is red, because treating a broken check as a
    # pass is how data gets deleted on a failed API call.
    RUN_DONE_CACHE[$key]=no
    log "  ERROR: could not verify run ${rid}: $(printf '%s' "$raw" | head -1)"
    RED=1
    return 1
  fi
  st=$(printf '%s' "$raw" | jq -r '.status // ""' 2>/dev/null || true)
  if [ "$st" = "completed" ]; then
    return 0
  fi
  RUN_DONE_CACHE[$key]=no
  case "$st" in
    ""|"{"*) log "  skip: run ${rid} is gone or unreadable, not completed" ;;
    *)       log "  skip: run ${rid} is now '${st}', not completed" ;;
  esac
  return 1
}

# One delete, with budget enforcement. 404 means already gone (idempotent, not
# an error). Exit codes: 0 = gone (or was gone), 1 = budget spent, 2 = error
# (sets RED).
try_delete() {  # try_delete <api-path> <label>
  local path=$1 label=$2 out
  if [ "$DELETES" -ge "$MAX_DELETES" ]; then
    return 1
  fi
  DELETES=$((DELETES + 1))
  if out=$(gh api -X DELETE "$path" 2>&1); then
    return 0
  fi
  case "$out" in
    *"HTTP 404"*|*"Not Found"*) return 0 ;;
  esac
  log "  ERROR deleting ${label}: $(printf '%s' "$out" | head -1)"
  RED=1
  return 2
}

log "run-gc start (mode=$([ "$APPLY" -eq 1 ] && echo apply || echo dry-run), days=$DAYS, keep-last=$KEEP_LAST, max-deletes=$MAX_DELETES)"
log "cutoff: runs created before ${CUTOFF}"

# The deletes need a `workflow` scoped token, but *listing* runs works without
# it, so a missing scope would only surface as a 403 halfway through a pass.
# Check it up front (the issue asks for exactly this). Fine-grained tokens expose
# no scope header; then the check is skipped with a note instead of blocking.
check_workflow_scope() {
  local headers scopes
  if ! headers=$(gh api -i /user 2>&1 | tr -d '\r'); then
    # A failed probe is not a pass: the scope stays unverified, and deleting on an
    # unverified scope is exactly what this check exists to prevent.
    log "ERROR: could not read token scopes: $(printf '%s' "$headers" | head -1)"
    return 1
  fi
  # An absent header means a fine-grained token (no scope model to read); an
  # EMPTY header means a classic token that carries no scopes at all. Those are
  # not the same thing and only the first one may be waved through.
  if ! printf '%s' "$headers" | grep -qi '^x-oauth-scopes:'; then
    log "NOTE: token exposes no X-OAuth-Scopes header (fine-grained token?); the workflow scope is assumed"
    return 0
  fi
  scopes=$(printf '%s' "$headers" | grep -i '^x-oauth-scopes:' | head -1 \
    | sed 's/^[^:]*:[[:space:]]*//' | tr -d '\r')
  if [ -z "$scopes" ]; then
    log "ERROR: the token reports no scopes at all (empty X-OAuth-Scopes); it cannot delete runs"
    return 1
  fi
  case ",$(printf '%s' "$scopes" | tr -d ' ')," in
    *",workflow,"*) return 0 ;;
  esac
  log "ERROR: token has no 'workflow' scope (has: ${scopes}); run and artifact deletions need it"
  return 1
}

if ! check_workflow_scope; then
  if [ "$APPLY" -eq 1 ]; then
    log "RESULT: RED — refusing to run --apply without a verified workflow scope"
    exit 2
  fi
  RED=1
  log "WARNING: dry run continues with an unverified workflow scope, but --apply would refuse"
fi

# Hard scope gate, before anything is read or deleted: this pool serves exactly
# these owners. It also closes the environment bypass — ORG/PERSONAL pointing at
# another owner, or --repo with a foreign owner, stops the run here.
ALLOWED_OWNERS=(m0nklabs)
[ "$INCLUDE_PERSONAL" -eq 1 ] && ALLOWED_OWNERS+=(m0nk111)
owner_allowed() {
  local owner=$1 a
  for a in "${ALLOWED_OWNERS[@]}"; do
    [ "$owner" = "$a" ] && return 0
  done
  return 1
}
owner_allowed "$ORG" || {
  echo "ORG=${ORG} is outside the permitted owners (${ALLOWED_OWNERS[*]})" >&2
  exit 2
}
if [ "$INCLUDE_PERSONAL" -eq 1 ]; then
  owner_allowed "$PERSONAL" || {
    echo "PERSONAL=${PERSONAL} is outside the permitted owners (${ALLOWED_OWNERS[*]})" >&2
    exit 2
  }
fi
REPO_LIST="$TMP/repos.txt"
: > "$REPO_LIST"
if [ "${#REPOS[@]}" -gt 0 ]; then
  printf '%s\n' "${REPOS[@]}" > "$REPO_LIST"
else
  # Discovery is collected into temp files first: a partial write must never end
  # up in the list we are about to act on, and stderr is quoted, not discarded.
  if ! gh api "/orgs/${ORG}/repos" --paginate \
    --jq '.[] | select(.archived|not) | .full_name' \
    > "$TMP/org-repos.txt" 2>"$TMP/org-repos.err"; then
    log "ERROR: could not list the repos of ${ORG}: $(head -n 1 "$TMP/org-repos.err" 2>/dev/null)"
    exit 1
  fi
  cat "$TMP/org-repos.txt" >> "$REPO_LIST"
  if [ "$INCLUDE_PERSONAL" -eq 1 ]; then
    # /users/<name>/repos lists PUBLIC repos only; private ones would be silently
    # dropped from the scope the operator asked for. /user/repos sees everything
    # the token may access, so filter it down to the permitted personal owner.
    if ! gh api "/user/repos?affiliation=owner,collaborator,organization_member&per_page=100" --paginate \
      --jq ".[] | select(.archived|not) | select(.owner.login == \"${PERSONAL}\") | .full_name" \
      > "$TMP/personal-repos.txt" 2>"$TMP/personal-repos.err"; then
      log "ERROR: could not list the repos of ${PERSONAL}: $(head -n 1 "$TMP/personal-repos.err" 2>/dev/null)"
      log "RESULT: RED — refusing to run on a partial repository list"
      exit 1
    fi
    # An empty personal list means the requested scope silently vanished; that is
    # an error, not an empty result.
    if [ ! -s "$TMP/personal-repos.txt" ]; then
      log "ERROR: --personal was requested but no repositories of ${PERSONAL} resolved; refusing to drop that scope silently"
      log "RESULT: RED — refusing to run on a partial repository list"
      exit 1
    fi
    cat "$TMP/personal-repos.txt" >> "$REPO_LIST"
  fi
fi
sort -u "$REPO_LIST" -o "$REPO_LIST"
REPO_COUNT=$(wc -l < "$REPO_LIST" | tr -d ' ')
log "targets: ${REPO_COUNT} repo(s)"

scope_bad=0
while IFS= read -r repo; do
  [ -n "$repo" ] || continue
  owner_allowed "${repo%%/*}" || {
    log "ERROR: repository outside the permitted scope: ${repo} (allowed owners: ${ALLOWED_OWNERS[*]})"
    scope_bad=1
  }
done < "$REPO_LIST"
if [ "$scope_bad" -eq 1 ]; then
  log "RESULT: RED — refusing to run against repositories outside the permitted owners"
  exit 2
fi



while IFS= read -r repo; do
  [ -n "$repo" ] || continue

  # How many candidates do we want to see for this repo? No more than the budget
  # that is left — paging deeper would only spend calls we cannot use anyway.
  target=$MAX_DELETES
  if [ "$APPLY" -eq 1 ]; then
    remaining=$((MAX_DELETES - DELETES))
    if [ "$remaining" -le 0 ]; then
      log "budget spent (${DELETES}/${MAX_DELETES} delete calls) — remaining repos are not inspected"
      break
    fi
    target=$remaining
  fi

  # 1. Fetch runs: page unfiltered, newest first. Stop once we have collected
  #    enough DELETION-ELIGIBLE candidates. Counting merely old runs would stall
  #    forever when keep-last protects a long prefix of them: the loop would stop
  #    before ever reaching the first eligible run.
  : > "$RUNS_TSV"
  page=1
  cand_so_far=0
  fetch_failed=0
  capped=0
  target_capped=0
  while [ "$page" -le "$MAX_PAGES" ]; do
    if ! page_json=$(gh api "/repos/${repo}/actions/runs?per_page=100&page=${page}" 2>&1); then
      log "${repo}: ERROR fetching runs (page ${page}): $(printf '%s' "$page_json" | head -1)"
      fetch_failed=1
      break
    fi
    meta=$(printf '%s' "$page_json" | jq -r --arg c "$CUTOFF" '
      [ (.workflow_runs | length),
        ([.workflow_runs[].created_at] | min // ""),
        ([.workflow_runs[] | select(.created_at < $c)] | length) ] | @tsv
    ' 2>/dev/null) || meta=""
    if [ -z "$meta" ]; then
      log "${repo}: ERROR parsing runs (page ${page})"
      fetch_failed=1
      break
    fi
    IFS=$'\t' read -r n _oldest page_old <<< "$meta" || true
    n=${n:-0}; page_old=${page_old:-0}
    [ "$n" -gt 0 ] || break

    printf '%s' "$page_json" | jq -r \
      '.workflow_runs[] | [.id, .workflow_id, .created_at, .status] | @tsv' >> "$RUNS_TSV"
    # ISO-8601 UTC sorts lexicographically; everything after this page is older.
    if [ "$page_old" -gt 0 ]; then
      cand_so_far=$(compute_candidates)
    fi
    if [ "$cand_so_far" -ge "$target" ]; then
      target_capped=1
      break
    fi
    page=$((page + 1))
    [ "$page" -gt "$MAX_PAGES" ] && capped=1
  done
  if [ "$capped" -eq 1 ]; then
    PARTIAL_REPOS=$((PARTIAL_REPOS + 1))
    log "PARTIAL: ${repo} exceeded ${MAX_PAGES} run pages ($((MAX_PAGES * 100)) runs); only that prefix was inspected, the rest waits for the next pass (raise RUN_GC_MAX_PAGES to see more)"
  fi

  # A half listing is more dangerous than no listing: never delete based on an
  # incomplete picture — and a skipped repo is a failed pass, not a quiet one.
  if [ "$fetch_failed" -eq 1 ]; then
    RED=1
    log "${repo}: SKIPPED (run listing incomplete)"
    continue
  fi

  total_runs=$(wc -l < "$RUNS_TSV" | tr -d ' ')
  [ "$total_runs" -gt 0 ] || continue

  # 2. Final candidate list for this repo (same rule the loop used to decide it
  #    had collected enough).
  cand_count=$(compute_candidates)

  # A dry run stops collecting once it has --max-deletes worth of candidates, so
  # a big repo under-reports its backlog. Say so rather than quietly reporting a
  # low number.
  if [ "$target_capped" -eq 1 ] && [ "$APPLY" -eq 0 ]; then
    log "${repo}: NOTE — collection stopped at ${cand_count} candidates (the --max-deletes budget); the real backlog may be larger, raise --max-deletes for a full count"
  fi

  # 3. Every artifact older than the cutoff, deleted on its own and BEFORE the
  #    runs, and only for runs that are themselves being deleted. See safety
  #    note 3. The inventory is completed before the first delete: mutating an
  #    offset-paginated list while paging makes later pages shift and skip.
  : > "$ARTS_TSV"
  apage=1
  art_failed=0
  while [ "$apage" -le "$MAX_PAGES" ]; do
    if ! art_json=$(gh api "/repos/${repo}/actions/artifacts?per_page=100&page=${apage}" 2>&1); then
      log "${repo}: ERROR fetching artifacts (page ${apage}): $(printf '%s' "$art_json" | head -1)"
      art_failed=1
      break
    fi
    an=$(printf '%s' "$art_json" | jq -r 'if (.artifacts|type)=="array" then (.artifacts|length) else error("bad listing") end' 2>/dev/null || echo "")
    if [ -z "$an" ]; then
      log "${repo}: ERROR parsing artifacts (page ${apage})"
      art_failed=1
      break
    fi
    [ "$an" -gt 0 ] || break
    # No age filter here: a re-run can attach recent artifacts to an old run, and
    # the run delete would still destroy them. Eligibility is decided by the
    # owning run below, so nothing is cascaded uncounted.
    printf '%s' "$art_json" | jq -r '
      .artifacts[]
      | [.id, (.workflow_run.id // 0), .size_in_bytes, .name] | @tsv
    ' >> "$ARTS_TSV" 2>/dev/null || true
    apage=$((apage + 1))
  done
  # Running off the page cap means we never saw the end of the list: an
  # incomplete inventory, which must fail the repo closed rather than report a
  # clean pass over artifacts that were never counted.
  if [ "$apage" -gt "$MAX_PAGES" ]; then
    log "${repo}: ERROR artifact listing exceeded ${MAX_PAGES} pages; inventory incomplete"
    art_failed=1
  fi

  # An incomplete artifact inventory means we cannot account for what a run delete
  # would take with it, so the whole repo is skipped. That is a red outcome.
  if [ "$art_failed" -eq 1 ]; then
    RED=1
    log "${repo}: SKIPPED (artifact listing incomplete, no runs deleted)"
    continue
  fi

  # Only artifacts whose run is in the candidate set; the rest belong to kept or
  # still-running runs and to GitHub's own cascade.
  cut -f1 "$CAND_IDS" | sort -u > "$TMP/cand-ids.txt"
  # Deduplicate by artifact id: a concurrent upload can shift one across an
  # offset-page boundary, and a second DELETE (404) would double-count its bytes
  # and burn another budget slot.
  awk -F'\t' -v candfile="$TMP/cand-ids.txt" '
    FILENAME == candfile { eligible[$1] = 1; next }
    { if (seen_art[$1]++) next }
    ($2 in eligible)
  ' "$TMP/cand-ids.txt" "$ARTS_TSV" > "$ARTS_ELIGIBLE"

  # Map run -> its eligible artifacts, so a run's artifacts are deleted
  # immediately before that run instead of in a separate repo-wide pass. The
  # window in which a rerun could attach artifacts the inventory does not know
  # about shrinks from minutes to one API round-trip, and it costs no extra call.
  ART_OF_RUN=()
  while IFS=$'\t' read -r aid run_id abytes aname; do
    [ -n "$aid" ] || continue
    ART_OF_RUN[$run_id]+="${aid}"$'\t'"${abytes:-0}"$'\t'"${aname}"$'\n'
  done < "$ARTS_ELIGIBLE"

  runs_deleted=0
  runs_left=0
  arts_deleted=0
  arts_bytes=0
  deferred=0
  while IFS=$'\t' read -r rid rcreated; do
    [ -n "$rid" ] || continue
    if [ "$APPLY" -eq 1 ] && [ "$DELETES" -ge "$MAX_DELETES" ]; then
      runs_left=$((cand_count - runs_deleted))
      break
    fi
    run_still_completed "$repo" "$rid" || continue

    if [ "$APPLY" -eq 0 ]; then
      runs_deleted=$((runs_deleted + 1))
      while IFS=$'\t' read -r aid abytes aname; do
        [ -n "$aid" ] || continue
        arts_deleted=$((arts_deleted + 1))
        arts_bytes=$((arts_bytes + ${abytes:-0}))
      done <<< "${ART_OF_RUN[$rid]:-}"
      continue
    fi

    # Artifacts of THIS run first, then the run itself.
    abort=""
    while IFS=$'\t' read -r aid abytes aname; do
      [ -n "$aid" ] || continue
      # Never pay for a delete the budget will refuse.
      if [ "$DELETES" -ge "$MAX_DELETES" ]; then abort=budget; break; fi
      # Revalidate before EACH artifact: with several artifacts on one run, a retry
      # starting between two deletes would otherwise lose the rest of them.
      if ! run_still_completed "$repo" "$rid"; then abort=stale; break; fi
      rc=0
      try_delete "/repos/${repo}/actions/artifacts/${aid}" "artifact ${aid} (${aname})" || rc=$?
      # rc=1 is the budget, rc=2 a real failure. Either way this run must not be
      # deleted: its cascade would remove an artifact that never reached the
      # accounting, which is exactly what the totals must not do.
      if [ "$rc" -eq 1 ]; then abort=budget; break; fi
      if [ "$rc" -ne 0 ]; then abort=fail; break; fi
      arts_deleted=$((arts_deleted + 1))
      arts_bytes=$((arts_bytes + ${abytes:-0}))
    done <<< "${ART_OF_RUN[$rid]:-}"

    # A spent budget is not a deferral: the tail simply waits for the next pass.
    if [ "$abort" = budget ]; then
      runs_left=$((cand_count - runs_deleted))
      break
    fi
    if [ "$abort" = stale ] || [ "$abort" = fail ]; then
      deferred=$((deferred + 1))
      continue
    fi

    # Final guard before the run delete: if the run still owns artifacts we did not
    # inventory (a rerun finished in between), defer it instead of letting the
    # cascade destroy them unaccounted. This is the one call the accounting needs.
    if [ "$DELETES" -ge "$MAX_DELETES" ]; then
      runs_left=$((cand_count - runs_deleted))
      break
    fi
    CHECK_CALLS=$((CHECK_CALLS + 1))
    if ! left_raw=$(gh api "/repos/${repo}/actions/runs/${rid}/artifacts?per_page=1" 2>&1); then
      case "$left_raw" in
        # Gone between the two calls: nothing left to count, nothing to delete.
        *"HTTP 404"*|*"Not Found"*)
          log "  skip: run ${rid} vanished before its delete"
          continue ;;
      esac
      # Anything else (403, 5xx, network) means the count is unknown. Deferring is
      # right, but it is also a failed API call and must not leave the pass green.
      log "  ERROR: could not inventory artifacts of run ${rid}: $(printf '%s' "$left_raw" | head -1)"
      RED=1
      deferred=$((deferred + 1))
      continue
    fi
    left_arts=$(printf '%s' "$left_raw" | jq -r '.total_count // ""' 2>/dev/null || true)
    case "$left_arts" in
      ''|*[!0-9]*)
        log "  ERROR: unreadable artifact count for run ${rid}"
        RED=1
        deferred=$((deferred + 1))
        continue ;;
    esac
    if [ "$left_arts" != "0" ]; then
      log "  skip: run ${rid} still owns ${left_arts} artifact(s) this pass did not inventory; deferred"
      deferred=$((deferred + 1))
      continue
    fi

    # Last gate: a rerun that started during the artifact deletes may not have
    # uploaded anything yet (so the inventory above reads 0) and would be deleted
    # while active. Never lean on GitHub to reject that.
    if ! run_still_completed "$repo" "$rid"; then
      deferred=$((deferred + 1))
      continue
    fi

    rc=0
    try_delete "/repos/${repo}/actions/runs/${rid}" "run ${rid} (${rcreated})" || rc=$?
    if [ "$rc" -eq 1 ]; then
      runs_left=$((cand_count - runs_deleted))
      break
    fi
    [ "$rc" -eq 0 ] && runs_deleted=$((runs_deleted + 1))
  done < "$CAND_IDS"
  LEFT_DEFERRED=$((LEFT_DEFERRED + deferred))

  if [ "$runs_deleted" -gt 0 ] || [ "$arts_deleted" -gt 0 ]; then
    log "${repo}: $([ "$APPLY" -eq 1 ] && echo deleted || echo 'would delete') — runs=${runs_deleted} artifacts=${arts_deleted} ($(numfmt --to=iec --suffix=B "$arts_bytes" 2>/dev/null || echo "${arts_bytes}B"))$([ "$runs_left" -gt 0 ] && echo " — left=${runs_left} (budget spent)")"
  fi
  STAT_RUNS=$((STAT_RUNS + runs_deleted))
  STAT_ARTIFACTS=$((STAT_ARTIFACTS + arts_deleted))
  STAT_BYTES=$((STAT_BYTES + arts_bytes))
  LEFT_RUNS=$((LEFT_RUNS + runs_left))
done < "$REPO_LIST"

log "done — $([ "$APPLY" -eq 1 ] && echo deleted || echo 'potentially removable'): runs=${STAT_RUNS} artifacts=${STAT_ARTIFACTS} bytes=$(numfmt --to=iec --suffix=B "$STAT_BYTES" 2>/dev/null || echo "${STAT_BYTES}B") (artifact bytes; log bytes are not exposed by the API)"
log "API calls: ${DELETES}/${MAX_DELETES} delete calls used, ${CHECK_CALLS} status revalidations$([ "$LEFT_RUNS" -gt 0 ] && echo " — ${LEFT_RUNS} runs await the next pass")$([ "$LEFT_DEFERRED" -gt 0 ] && echo " — ${LEFT_DEFERRED} runs deferred (artifact accounting)")"

[ "$PARTIAL_REPOS" -gt 0 ] && log "PARTIAL PASS: ${PARTIAL_REPOS} repo(s) were only inspected up to ${MAX_PAGES} pages; their remaining history waits for the next pass"

if [ "$RED" -eq 1 ]; then
  log "RESULT: RED — API errors occurred (see the ERROR lines above)"
  exit 1
fi
if [ "$APPLY" -eq 0 ]; then
  log "dry run: nothing deleted. Use --apply to actually do this."
fi
