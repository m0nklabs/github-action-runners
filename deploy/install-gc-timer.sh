#!/usr/bin/env bash
#
# install-gc-timer.sh — installeer de periodieke runner-opruiming als
# systemd USER-timer (geen root nodig: de runner-mappen zijn van flip).
#
# Waarom user-scope: de runner-services draaien als `flip`, de mappen zijn van
# `flip`, en `gh` (voor de busy-check) is in de user-scope geauthenticeerd.
# Linger staat aan op deze host, dus de timer draait ook zonder login-sessie.
#
# Gebruik: ./deploy/install-gc-timer.sh [--uninstall]
set -euo pipefail

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UNIT_DIR="${HOME}/.config/systemd/user"

if [[ "${1:-}" == "--uninstall" ]]; then
  systemctl --user disable --now runner-gc.timer 2>/dev/null || true
  rm -f "${UNIT_DIR}/runner-gc.timer" "${UNIT_DIR}/runner-gc.service"
  systemctl --user daemon-reload
  echo "runner-gc timer verwijderd."
  exit 0
fi

mkdir -p "${UNIT_DIR}"
# De unit wordt gegenereerd met het werkelijke BASE_DIR: een vaste ExecStart
# zou bij installatie vanuit een andere checkout naar een ander script wijzen.
sed "s|^ExecStart=.*|ExecStart=${BASE_DIR}/bin/runner-gc.sh --apply|" \
  "${BASE_DIR}/deploy/runner-gc.service" > "${UNIT_DIR}/runner-gc.service"
install -m 0644 "${BASE_DIR}/deploy/runner-gc.timer"   "${UNIT_DIR}/runner-gc.timer"

# Het script moet uitvoerbaar zijn; de unit verwijst naar het vaste pad.
chmod +x "${BASE_DIR}/bin/runner-gc.sh"

systemctl --user daemon-reload
systemctl --user enable --now runner-gc.timer

echo "Geïnstalleerd. Volgende run:"
systemctl --user list-timers runner-gc.timer --no-legend
echo "Nu één keer droog testen: ${BASE_DIR}/bin/runner-gc.sh"
echo "Echt opruimen:             ${BASE_DIR}/bin/runner-gc.sh --apply"