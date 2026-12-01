#!/usr/bin/env bash
#
# install-run-gc-timer.sh — install the nightly GitHub-side REPORT as a systemd
# USER timer. It reports what could be cleaned up; it never deletes. Deletion
# stays an explicit --apply by an operator or an agent that reads the output.
#
# Why user scope: `gh` is authenticated in the user scope, the script only talks
# to the GitHub API and touches no root-owned path. Linger is enabled on this
# host, so the timer also fires without a login session.
#
# The timer is separate from runner-gc.timer on purpose: this one needs no busy
# gate on the runners (it never touches the host) but does need a `workflow`
# scoped token. Keeping them apart means one can be disabled without the other.
#
# Gebruik: ./deploy/install-run-gc-timer.sh [--uninstall]
#
set -euo pipefail

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UNIT_DIR="${HOME}/.config/systemd/user"

# Print the header comment block only: stop at the first non-comment line, so
# --help can never leak executable code when the header grows or shrinks.
usage() {
  awk 'NR > 1 { if ($0 ~ /^#/) { sub(/^# ?/, ""); print } else { exit } }' "${BASH_SOURCE[0]}"
}

UNINSTALL=0
for arg in "$@"; do
  case "$arg" in
    --uninstall) UNINSTALL=1 ;;
    --help|-h) usage; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

if [ "$UNINSTALL" -eq 1 ]; then
  systemctl --user disable --now run-gc.timer 2>/dev/null || true
  rm -f "${UNIT_DIR}/run-gc.timer" "${UNIT_DIR}/run-gc.service"
  systemctl --user daemon-reload
  echo "run-gc timer removed."
  exit 0
fi

mkdir -p "${UNIT_DIR}"
# The unit is generated with the real BASE_DIR: a hard-coded ExecStart would
# point at another checkout when installed from elsewhere.
# The path is escaped for the sed *replacement* (where `&` and `\` are special)
# and quoted for systemd, so a checkout path with spaces or `&` still yields a
# valid ExecStart instead of an unparseable unit.
# Escapes for two different languages, in this order: first systemd's quoted
# string and specifier rules (\ -> \\, " -> \", % -> %%), then sed's replacement
# rules (\ and & are special). Skipping the first pass would let a quote or a
# backslash in the checkout path produce an invalid or altered ExecStart.
escaped=$(printf '%s' "${BASE_DIR}" \
  | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/%/%%/g' \
  | sed -e 's/[\\&|]/\\&/g')
sed "s|^ExecStart=.*|ExecStart=\"${escaped}/bin/run-gc.sh\"|" \
  "${BASE_DIR}/deploy/run-gc.service" > "${UNIT_DIR}/run-gc.service"
install -m 0644 "${BASE_DIR}/deploy/run-gc.timer" "${UNIT_DIR}/run-gc.timer"

# De unit verwijst naar het vaste pad; het script moet uitvoerbaar zijn.
chmod +x "${BASE_DIR}/bin/run-gc.sh"

systemctl --user daemon-reload
systemctl --user enable --now run-gc.timer

echo "Installed (report-only: the timer never deletes). Next runs:"
systemctl --user list-timers 'run-gc*.timer' --no-pager 2>/dev/null | head -5 || true
echo "Report now:  ${BASE_DIR}/bin/run-gc.sh"
echo "Log:         journalctl --user -u run-gc.service -n 40 --no-pager"
echo "Deleting is a separate, deliberate act: ${BASE_DIR}/bin/run-gc.sh --apply"
