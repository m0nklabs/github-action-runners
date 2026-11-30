#!/usr/bin/env bash
#
# install-gc-timer.sh — install the periodic runner cleanup as systemd USER
# timers (no root needed: the runner directories are owned by flip).
#
# Two timers are installed:
#   runner-gc.timer        — nightly: old runner versions, _diag logs, stale
#                            checkouts, dangling docker images/build cache.
#   runner-gc-tools.timer  — monthly: tool cache (_work/_tool) pruning. Costs a
#                            re-download of pruned toolchains, so it runs far
#                            less often. Skip with --no-tools.
#
# Why user scope: the runner services draaien als `flip`, de mappen zijn van
# `flip`, en `gh` (voor de busy-check) is in de user-scope geauthenticeerd.
# Linger staat aan op deze host, dus de timer draait ook zonder login-sessie.
#
# Gebruik: ./deploy/install-gc-timer.sh [--no-tools] [--uninstall]
set -euo pipefail

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UNIT_DIR="${HOME}/.config/systemd/user"

# Print the header comment block only: stop at the first non-comment line, so
# --help can never leak executable code when the header grows or shrinks.
usage() {
  awk 'NR > 1 { if ($0 ~ /^#/) { sub(/^# ?/, ""); print } else { exit } }' "${BASH_SOURCE[0]}"
}

UNINSTALL=0
INSTALL_TOOLS=1
for arg in "$@"; do
  case "$arg" in
    --uninstall) UNINSTALL=1 ;;
    --no-tools) INSTALL_TOOLS=0 ;;
    --help|-h) usage; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

if [ "$UNINSTALL" -eq 1 ]; then
  for t in runner-gc runner-gc-tools; do
    systemctl --user disable --now "${t}.timer" 2>/dev/null || true
    rm -f "${UNIT_DIR}/${t}.timer" "${UNIT_DIR}/${t}.service"
  done
  systemctl --user daemon-reload
  echo "runner-gc timers removed."
  exit 0
fi

mkdir -p "${UNIT_DIR}"
# The units are generated with the real BASE_DIR: a hard-coded ExecStart would
# point at another script when installed from a different checkout.
sed "s|^ExecStart=.*|ExecStart=${BASE_DIR}/bin/runner-gc.sh --apply|" \
  "${BASE_DIR}/deploy/runner-gc.service" > "${UNIT_DIR}/runner-gc.service"
install -m 0644 "${BASE_DIR}/deploy/runner-gc.timer" "${UNIT_DIR}/runner-gc.timer"

# Het script moet uitvoerbaar zijn; de unit verwijst naar het vaste pad.
chmod +x "${BASE_DIR}/bin/runner-gc.sh"

systemctl --user daemon-reload
systemctl --user enable --now runner-gc.timer

if [ "$INSTALL_TOOLS" -eq 1 ]; then
  sed "s|^ExecStart=.*|ExecStart=${BASE_DIR}/bin/runner-gc.sh --apply --tools|" \
    "${BASE_DIR}/deploy/runner-gc-tools.service" > "${UNIT_DIR}/runner-gc-tools.service"
  install -m 0644 "${BASE_DIR}/deploy/runner-gc-tools.timer" "${UNIT_DIR}/runner-gc-tools.timer"
  systemctl --user daemon-reload
  systemctl --user enable --now runner-gc-tools.timer
else
  # Keep --no-tools idempotent: it also removes a previously installed timer.
  systemctl --user disable --now runner-gc-tools.timer 2>/dev/null || true
  rm -f "${UNIT_DIR}/runner-gc-tools.timer" "${UNIT_DIR}/runner-gc-tools.service"
  systemctl --user daemon-reload
fi

echo "Installed. Next runs:"
systemctl --user list-timers 'runner-gc*.timer' --no-pager 2>/dev/null | head -5 || true
echo "Dry-run once:   ${BASE_DIR}/bin/runner-gc.sh"
echo "Apply for real: ${BASE_DIR}/bin/runner-gc.sh --apply"