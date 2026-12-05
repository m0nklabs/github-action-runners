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
# Run this as the normal user (flip), NOT with sudo: `gh` reads its credentials
# from that user's hosts.yml, and sudo would hand gh a root environment without
# them. --services elevates only the svc.sh commands (sudo -n, falling back to
# printing the exact command).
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

# svc.sh needs root. Run it directly when we are root, otherwise via sudo -n so an
# unattended run never hangs on a password prompt; the caller reports the failure.
svc_as_root() {  # svc_as_root <dir> <svc.sh arguments...>
  local dir=$1
  shift
  if [ "$(id -u)" -eq 0 ]; then
    ( cd "$dir" && ./svc.sh "$@" )
  else
    ( cd "$dir" && sudo -n ./svc.sh "$@" )
  fi
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
# grep exits 1 when nothing matches; under `pipefail` that would kill the script
# silently on an empty manifest instead of reporting it. `|| true` keeps the
# emptiness check below in charge of the message and the exit code.
grep -vE '^[[:space:]]*(#|$)' "$MANIFEST" | tr -d ' \t' > "$TMP/repos.txt" || true

REPO_COUNT=$(wc -l < "$TMP/repos.txt" | tr -d ' ')
[ "$REPO_COUNT" -gt 0 ] || { echo "manifest is empty: ${MANIFEST}" >&2; exit 2; }

# A mistyped --only would filter every entry away and exit 0, which reads exactly
# like a successful restore. Fail instead.
if [ -n "$ONLY" ] && ! grep -qxF "$ONLY" "$TMP/repos.txt"; then
  echo "--only ${ONLY} is not in ${MANIFEST}; nothing would be done. Known repositories:" >&2
  sed 's/^/  /' "$TMP/repos.txt" >&2
  exit 2
fi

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

  # A registration on GitHub survives a rebuild; the local directory does not. So
  # "the name exists remotely" is NOT proof that this host has a working runner —
  # skip only when the directory is configured too, otherwise a fresh VM would skip
  # every runner it just unpacked and leave orphaned offline registrations behind.
  registered=0
  # --paginate is not optional here: the endpoint returns 30 per page, and a match
  # on a later page would otherwise read as "not registered" and send a configured
  # directory into the stale-config branch.
  if runners_raw=$(gh api --paginate "repos/${OWNER}/${repo}/actions/runners" \
       --jq ".runners[]? | select(.name == \"${name}\") | .name" 2>&1); then
    [ -n "$runners_raw" ] && registered=1
  else
    # An expired token or a failing API is NOT "no registration": reporting the
    # runner as missing would invite a pointless registration attempt and hide the
    # real problem.
    case "$runners_raw" in
      "{"*) detail="API returned an error body" ;;
      *)    detail=$(printf '%s' "$runners_raw" | head -1) ;;
    esac
    log "${repo}: ERROR — could not read the runner list: ${detail}"
    failed=$((failed + 1))
    continue
  fi
  configured=0
  [ -f "${dir}/.runner" ] && configured=1

  if [ "$configured" -eq 1 ] && [ "$registered" -eq 0 ]; then
    # config.sh refuses to configure a directory that is already configured, and
    # --replace only replaces the REMOTE registration. So this state needs a local
    # deconfigure first; pretending to register would fail confusingly.
    printf -v qdir '%q' "$dir"
    log "${repo}: ERROR — ${dir}/.runner exists but GitHub has no registration for ${name}; remove the local config first (cd ${qdir} && ./config.sh remove --token <token>, or delete .runner and .credentials*) and run again"
    failed=$((failed + 1))
    continue
  fi

  if [ "$registered" -eq 1 ] && [ "$configured" -eq 1 ]; then
    present=$((present + 1))
    log "${repo}: already registered and configured — registration skipped"
  else
    missing=$((missing + 1))
    if [ "$registered" -eq 1 ]; then
      log "${repo}: stale registration on GitHub without local config — will replace it"
    fi

    if [ ! -x "${dir}/config.sh" ]; then
      log "${repo}: ERROR — ${dir}/config.sh is missing; unpack the runner tarball there first (README \"Installatie / herinstallatie\")"
      failed=$((failed + 1))
      continue
    fi

    if [ "$APPLY" -eq 0 ]; then
      log "${repo}: would register as ${name} in ${dir}, then set .path"
    else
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
    fi
  fi

  # Services are handled on their own: adding --services to an earlier --apply run
  # must still install the units, so this cannot sit behind the registration branch.
  # But a dry run must not touch systemd, however passwordless sudo happens to be:
  # without --apply this only says what it would do.
  if [ "$SERVICES" -eq 1 ]; then
    # The dry-run branch comes first on purpose: svc.sh is GENERATED by config.sh,
    # so on a freshly unpacked bundle it does not exist yet and demanding it would
    # fail a dry run over something --apply would create.
    if [ "$APPLY" -eq 0 ]; then
      log "${repo}: would install and start ${unit} (needs root)"
    elif [ ! -x "${dir}/svc.sh" ]; then
      log "${repo}: ERROR — ${dir}/svc.sh is missing (it is generated by config.sh); cannot install the unit"
      failed=$((failed + 1))
    elif systemctl list-unit-files --no-legend "$unit" 2>/dev/null | grep -q "^${unit}"; then
      # svc.sh refuses to install an existing unit; retrying a finished run would
      # otherwise fail every entry and never reach `start`.
      log "${repo}: unit already installed — install skipped"
      if svc_as_root "$dir" start 2>/dev/null; then
        log "${repo}: service ${unit} started"
      else
        log "${repo}: ERROR — ${unit} did not start; check: journalctl -u ${unit}"
        failed=$((failed + 1))
      fi
    else
      # svc.sh install only installs and enables; without `start` the restored
      # runners stay offline and a post-rebuild runbook ends in a dead pool.
      if svc_as_root "$dir" install flip 2>/dev/null; then
        if svc_as_root "$dir" start 2>/dev/null; then
          log "${repo}: service ${unit} installed and started"
        else
          log "${repo}: ERROR — ${unit} installed but did not start; check: journalctl -u ${unit}"
          failed=$((failed + 1))
        fi
      else
        # Print BOTH steps: install alone leaves the runner offline, and following
        # half a command is worse than following none.
        printf -v qdir '%q' "$dir"
        log "${repo}: service NOT installed — run: cd ${qdir} && sudo ./svc.sh install flip && sudo ./svc.sh start"
        failed=$((failed + 1))
      fi
    fi
  fi

done < "$TMP/repos.txt"

log "done — already=${present} missing=${missing} registered=${done_ok} failed=${failed}"
if [ "$APPLY" -eq 1 ] && [ "$SERVICES" -eq 1 ] && [ "$done_ok" -gt 0 ]; then
  if [ "$(id -u)" -eq 0 ]; then
    systemctl daemon-reload && log "systemd daemon-reload done"
  elif sudo -n systemctl daemon-reload 2>/dev/null; then
    log "systemd daemon-reload done (via sudo -n)"
  fi
fi

if [ "$failed" -gt 0 ]; then
  log "RESULT: RED — ${failed} repository/repositories failed"
  exit 1
fi
if [ "$APPLY" -eq 0 ]; then
  log "dry run: nothing registered. Use --apply to actually do this."
fi