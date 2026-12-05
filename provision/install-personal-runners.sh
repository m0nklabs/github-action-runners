#!/usr/bin/env bash
#
# install-personal-runners.sh — register the repo-scoped runners for the personal
# account (m0nk111) from provision/personal-runners.manifest.
#
# Why this exists: these runners were only ever directories on one host, each with
# its own config.sh/bin/externals and gitignored. A VM rebuild therefore erased the
# knowledge of which repositories had a runner — the one gap in the post-rebuild
# runbook (issue #15, item 6). The manifest is now the record, this script acts on
# it, and a commented-out line in the manifest is a recorded decision to drop that
# runner rather than restore it.
#
# These runners are deliberately NOT given the `gpu` label: they are repo-scoped
# runners for their own repositories, while the gpu label belongs to the central
# org pool (AGENTS.md rule 2). They also have no systemd drop-in for that reason.
#
# Usage:
#   ./provision/install-personal-runners.sh                    # report only
#   ./provision/install-personal-runners.sh --apply            # register the missing ones
#   ./provision/install-personal-runners.sh --only vllm        # one repository
#   ./provision/install-personal-runners.sh --apply --services # ... and install the units
#   ./provision/install-personal-runners.sh --help
#
# Safety: dry run is the default; a repository that already has
# m0nk111-<repo>-runner is skipped, so running it twice is harmless; an existing
# directory is never touched — the runner tarball has to be unpacked there first.
# Service installation needs root and therefore only happens with --services.
#
set -euo pipefail

OWNER="${OWNER:-m0nk111}"
BASE_DIR="${BASE_DIR:-/home/flip/github-action-runners-m0nk111}"
MANIFEST="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/personal-runners.manifest"
FULL_PATH="/home/flip/.npm-global/bin:/home/linuxbrew/.linuxbrew/bin:/usr/local/go/bin:/usr/local/bin:/home/flip/.local/bin:/home/flip/.cargo/bin:/home/flip/.local/share/pnpm:/usr/bin:/bin"

APPLY=0
SERVICES=0
ONLY=""

usage() {
  awk 'NR > 1 { if ($0 ~ /^#/) { sub(/^# ?/, ""); print } else { exit } }' "${BASH_SOURCE[0]}"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --apply)    APPLY=1 ;;
    --services) SERVICES=1 ;;
    --only)     ONLY="${2:?--only needs a repository name}"; shift ;;
    --help|-h)  usage; exit 0 ;;
    *)          echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

command -v gh >/dev/null 2>&1 || { echo "gh CLI not found" >&2; exit 2; }
[ -f "$MANIFEST" ] || { echo "manifest not found: ${MANIFEST}" >&2; exit 2; }

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
# grep exits 1 when nothing matches; under `pipefail` that would kill the script
# silently on an empty manifest instead of reporting it. `|| true` keeps the
# emptiness check below in charge of the message and the exit code.
grep -vE '^[[:space:]]*(#|$)' "$MANIFEST" | tr -d ' \t' > "$TMP/repos.txt" || true

REPO_COUNT=$(wc -l < "$TMP/repos.txt" | tr -d ' ')
[ "$REPO_COUNT" -gt 0 ] || { echo "manifest is empty: ${MANIFEST}" >&2; exit 2; }

log "install-personal-runners start (mode=$([ "$APPLY" -eq 1 ] && echo apply || echo dry-run), services=${SERVICES}, owner=${OWNER})"
log "manifest: ${REPO_COUNT} repo('s), base dir ${BASE_DIR}"

present=0
missing=0
done_ok=0
failed=0

while IFS= read -r repo; do
  [ -n "$repo" ] || continue
  if [ -n "$ONLY" ] && [ "$repo" != "$ONLY" ]; then
    continue
  fi

  dir="${BASE_DIR}/run-${repo}"
  name="${OWNER}-${repo}-runner"
  unit="actions.runner.${OWNER}-${repo}.${OWNER}-${repo}-runner.service"

  if gh api "repos/${OWNER}/${repo}/actions/runners" \
       --jq ".runners[]? | select(.name == \"${name}\") | .name" 2>/dev/null | grep -qx "$name"; then
    present=$((present + 1))
    log "${repo}: already registered — skipped"
    continue
  fi
  missing=$((missing + 1))

  if [ ! -x "${dir}/config.sh" ]; then
    log "${repo}: ERROR — ${dir}/config.sh is missing; unpack the runner tarball there first (README \"Installatie / herinstallatie\")"
    failed=$((failed + 1))
    continue
  fi

  if [ "$APPLY" -eq 0 ]; then
    log "${repo}: would register as ${name} in ${dir}, then set .path"
    continue
  fi

  token=$(gh api -X POST "repos/${OWNER}/${repo}/actions/runners/registration-token" --jq .token 2>/dev/null || true)
  if [ -z "$token" ]; then
    log "${repo}: ERROR — no registration token; does the gh token carry admin:org or repo rights on ${OWNER}/${repo}?"
    failed=$((failed + 1))
    continue
  fi

  if ( cd "$dir" && ./config.sh --url "https://github.com/${OWNER}/${repo}" --token "$token" \
         --name "$name" --work "_work" --unattended --replace >/dev/null ); then
    # config.sh writes a minimal PATH; without this a job cannot see /usr/local/bin
    # and friends (see deploy/install-services.sh for the same fix on the org pool).
    printf '%s\n' "$FULL_PATH" > "${dir}/.path"
    done_ok=$((done_ok + 1))
    log "${repo}: registered as ${name}, .path set"
  else
    log "${repo}: ERROR — config.sh failed"
    failed=$((failed + 1))
    continue
  fi

  if [ "$SERVICES" -eq 1 ]; then
    if [ "$(id -u)" -eq 0 ]; then
      ( cd "$dir" && ./svc.sh install flip ) && log "${repo}: service ${unit} installed"
    else
      log "${repo}: service NOT installed (needs root) — run: sudo ${dir}/svc.sh install flip"
    fi
  fi
done < "$TMP/repos.txt"

log "done — already=${present} missing=${missing} registered=${done_ok} failed=${failed}"
if [ "$APPLY" -eq 1 ] && [ "$SERVICES" -eq 1 ] && [ "$(id -u)" -eq 0 ] && [ "$done_ok" -gt 0 ]; then
  systemctl daemon-reload && log "systemd daemon-reload done"
fi

if [ "$failed" -gt 0 ]; then
  log "RESULT: RED — ${failed} repository/repositories failed"
  exit 1
fi
if [ "$APPLY" -eq 0 ]; then
  log "dry run: nothing registered. Use --apply to actually do this."
fi