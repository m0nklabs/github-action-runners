#!/usr/bin/env bash
#
# verify-pool.sh — controleer of de runner-pool in de gedocumenteerde staat is.
#
# Waarom dit bestaat: na de rebuild van 2026-12-05 stond de pool "gezond" — 4/4
# org-runners online, 18/18 personal runners actief — terwijl geen van de vier het
# `gpu`-label droeg. `gpu-ci.yml` scheduled op `runs-on: [self-hosted, Linux, gpu]`,
# dus al het GPU-werk in de org zou eindeloos in de wachtrij hebben gestaan terwijl
# de pool groen meldde. "online" is niet hetzelfde als "bruikbaar", en niets
# controleerde het verschil (issue #17).
#
# Dit script is de handmatige checklist uit de post-rebuild runbook (#15), maar dan
# uitvoerbaar: het raakt niets aan, het leest alleen, en de exitcode zegt of de pool
# in de gedocumenteerde staat is.
#
# Gebruik:
#   ./provision/verify-pool.sh            # rapport; exit 1 als er een FAIL is
#   ./provision/verify-pool.sh --strict   # WARN telt ook als fout; DRIFT nooit
#   ./provision/verify-pool.sh --help
#
# Exitcodes: 0 = alles in orde (of alleen WARN/DRIFT zonder --strict), 1 = minstens één FAIL
#            of WARN met --strict. DRIFT is puur informatief en nooit fataal.
#
set -euo pipefail

ORG="${ORG:-m0nklabs}"
PERSONAL="${PERSONAL:-m0nk111}"
# Overschrijfbaar: de runner-mappen staan in de echte checkout (gitignored), dus wie
# het script vanuit een worktree of een andere clone draait moet BASE_DIR kunnen
# zetten. Default is de checkout waarin het script zelf staat.
BASE_DIR="${BASE_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
PERSONAL_BASE="${PERSONAL_BASE:-/home/flip/github-action-runners-m0nk111}"
MANIFEST="${BASE_DIR}/provision/personal-runners.manifest"

# De PATH die deploy/install-services.sh in `.path` schrijft, en de GPU-omgeving uit
# de systemd drop-in. Hier alleen ter vergelijking: ze bestaan lang niet allemaal op
# een verse host, en dat is een driftmelding, geen fout.
DOC_PATH="/home/flip/.npm-global/bin:/home/linuxbrew/.linuxbrew/bin:/usr/local/go/bin:/usr/local/bin:/home/flip/.local/bin:/home/flip/.cargo/bin:/home/flip/.local/share/pnpm:/usr/bin:/bin"
GPU_VENV="/home/flip/venvs/gpu"

STRICT=0
usage() {
  awk 'NR > 1 { if ($0 ~ /^#/) { sub(/^# ?/, ""); print } else { exit } }' "${BASH_SOURCE[0]}"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --strict) STRICT=1 ;;
    --help|-h) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

FAILS=0
WARNS=0
DRIFTS=0

ok()    { printf '  OK    %s\n' "$*"; }
warn()  { printf '  WARN  %s\n' "$*"; WARNS=$((WARNS + 1)); }
drift() { printf '  DRIFT %s\n' "$*"; DRIFTS=$((DRIFTS + 1)); }
bad()   { printf '  FAIL  %s\n' "$*"; FAILS=$((FAILS + 1)); }
head_() { printf '\n%s\n' "$*"; }

command -v gh >/dev/null 2>&1 || { echo "gh CLI not found" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "jq not found" >&2; exit 2; }

# De user-timers zitten op de user-bus. Een non-interactieve shell heeft die env
# vaak niet gezet; zonder dit zou het timerhoofdstuk altijd "onbekend" zijn.
if [ -z "${XDG_RUNTIME_DIR:-}" ] && [ -d "/run/user/$(id -u)" ]; then
  export XDG_RUNTIME_DIR="/run/user/$(id -u)"
fi
if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ -S "${XDG_RUNTIME_DIR:-/nonexistent}/bus" ]; then
  export DBUS_SESSION_BUS_ADDRESS="unix:path=${XDG_RUNTIME_DIR}/bus"
fi

printf 'verify-pool — %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"

## 1. gh-scopes --------------------------------------------------------------
head_ "1. gh-authenticatie"
# Uit de headers van een echte API-call, niet uit `gh auth status`: bij meerdere
# accounts of hosts kan de eerste "Token scopes"-regel bij een inactief account
# horen, terwijl de calls hierna met het actieve token gaan.
if headers=$(gh api -i /user 2>&1); then
  # De header is optioneel (fine-grained tokens leveren hem niet): awk eindigt
  # met exit 0 ook zonder match, terwijl grep in deze pipefail-pipeline het
  # script zou afbreken vóór de waarschuwing hieronder.
  scopes=$(printf '%s\n' "$headers" | awk '
    !seen && tolower($0) ~ /^x-oauth-scopes:/ {
      sub(/^[^:]*:[[:space:]]*/, "")
      gsub(/[[:space:]]/, "")
      print
      seen = 1
    }')
  if [ -z "$scopes" ]; then
    warn "token geeft geen scope-header (fine-grained token?); scopes onverifieerbaar"
  else
    for need in admin:org workflow repo; do
      case ",${scopes}," in
        *",${need},"*) ok "scope '${need}' aanwezig" ;;
        *) bad "scope '${need}' ontbreekt — registratie en GitHub-opruiming werken dan niet" ;;
      esac
    done
  fi
else
  bad "kon /user niet lezen met het actieve token: $(printf '%s' "$headers" | head -1)"
fi

## 2. org-runners: online EN gelabeld ---------------------------------------
head_ "2. org-runners (online én bruikbaar)"
if ! runners=$(gh api "/orgs/${ORG}/actions/runners" --paginate 2>&1); then
  bad "kon de org-runners niet ophalen: $(printf '%s' "$runners" | head -1)"
  runners=""
fi
if [ -n "$runners" ]; then
  for n in 1 2 3 4; do
    name="m0nklabs-runner-${n}"
    line=$(printf '%s' "$runners" | jq -r --arg n "$name" '.runners[] | select(.name==$n) | "\(.status)|\([.labels[].name]|join(","))"' 2>/dev/null || true)
    if [ -z "$line" ]; then
      bad "${name}: niet geregistreerd"
      continue
    fi
    status=${line%%|*}
    labels=${line#*|}
    [ "$status" = "online" ] && ok "${name}: online" || bad "${name}: status=${status}"
    # GitHub matcht labels hoofdletterongevoelig; runs-on: [self-hosted, Linux, gpu]
    # vereist ze alle drie, niet alleen het gpu-label.
    normalized_labels=$(printf '%s' "$labels" | tr '[:upper:]' '[:lower:]')
    for need_label in self-hosted linux gpu; do
      case ",${normalized_labels}," in
        *",${need_label},"*) ok "${name}: heeft het ${need_label}-label" ;;
        *) bad "${name}: label '${need_label}' ONTBREEKT (labels: ${labels}) — gpu-ci.yml kan hier geen werk plaatsen" ;;
      esac
    done
  done
  extra=$(printf '%s' "$runners" | jq -r '[.runners[] | select(.name | test("^m0nklabs-runner-[1-4]$") | not) | .name] | join(",")' 2>/dev/null || true)
  [ -z "$extra" ] || warn "extra org-runners naast de pool van 4: ${extra}"
fi

## 3. units + mappen ---------------------------------------------------------
head_ "3. runner-units en -mappen"
units=0
for n in 1 2 3 4; do
  dir="${BASE_DIR}/actions-runner-${n}"
  unit="actions.runner.${ORG}.m0nklabs-runner-${n}.service"
  [ -d "$dir" ] && ok "map actions-runner-${n} bestaat" || bad "map ${dir} ontbreekt"
  if systemctl is-active --quiet "$unit" 2>/dev/null; then
    ok "${unit}: actief"
    units=$((units + 1))
  else
    bad "${unit}: niet actief"
  fi
done
[ "$units" -eq 4 ] || warn "slechts ${units}/4 org-runner-units actief"

# Een rebuild kan een vijfde map of unit achterlaten; 1..4 klopt dan nog steeds.
# Vergelijk daarom de volledige verzamelingen in plaats van alleen 1..4 te bekijken.
dir_nums=""
for d in "${BASE_DIR}"/actions-runner-*; do
  [ -d "$d" ] || continue                      # sluit de runner-tarball uit
  n=${d##*/actions-runner-}
  case "$n" in
    ''|*[!0-9]*) continue ;;                  # alleen actions-runner-<getal>
  esac
  dir_nums="${dir_nums}${n} "
done
unit_nums=$(systemctl list-unit-files --no-legend "actions.runner.${ORG}.m0nklabs-runner-*.service" 2>/dev/null \
  | awk '{print $1}' | sed -E "s/^actions\.runner\.${ORG}\.m0nklabs-runner-([0-9]+)\.service$/\1/" | sort -n | tr '\n' ' ' || true)
extra_dirs=$(for n in $dir_nums; do case " 1 2 3 4 " in *" ${n} "*) ;; *) printf '%s ' "$n" ;; esac; done)
extra_units=$(for n in $unit_nums; do case " 1 2 3 4 " in *" ${n} "*) ;; *) printf '%s ' "$n" ;; esac; done)
ok "mappen: ${dir_nums:-geen}"
ok "units:  ${unit_nums:-geen}"
[ -z "$extra_dirs" ] || warn "extra runner-map(pen) buiten de pool van 4: actions-runner-${extra_dirs}- (achtergebleven na een rebuild?)"
[ -z "$extra_units" ] || warn "extra runner-unit(s) buiten de pool van 4: ${extra_units} (installatie zonder map?)"

## 4. personal runners -------------------------------------------------------
head_ "4. personal runners (manifest)"
# -f only catches a missing file: an existing but unreadable manifest makes the
# process substitution below yield EOF and skip section 4 silently, so the pool
# could still report OK. Check readability (and regular-file) explicitly.
if [ ! -f "$MANIFEST" ] || [ ! -r "$MANIFEST" ]; then
  warn "manifest ontbreekt of is niet leesbaar (${MANIFEST}); personal runners niet gecontroleerd"
else
  while IFS= read -r repo; do
    [ -n "$repo" ] || continue
    unit="actions.runner.${PERSONAL}-${repo}.${PERSONAL}-${repo}-runner.service"
    name="${PERSONAL}-${repo}-runner"
    # Naam-lookup, geen aantallen: --jq met een length geeft één getal PER PAGINA
    # ("0\n0" bij twee pagina's), en dat las als "geregistreerd".
    if reg=$(gh api "/repos/${PERSONAL}/${repo}/actions/runners" --paginate \
         --jq ".runners[]? | select(.name==\"${name}\") | .name" 2>/dev/null); then
      if [ -n "$reg" ]; then
        ok "${repo}: geregistreerd"
      else
        bad "${repo}: niet geregistreerd (dir: ${PERSONAL_BASE}/run-${repo})"
      fi
    else
      warn "${repo}: registratie niet op te halen"
    fi
    systemctl is-active --quiet "$unit" 2>/dev/null \
      && ok "${repo}: unit actief" \
      || bad "${repo}: unit ${unit} niet actief"
  done < <(grep -vE '^[[:space:]]*(#|$)' "$MANIFEST" | tr -d ' \t')

  # mappen die niet in het manifest staan: melden, nooit opruimen
  for d in "${PERSONAL_BASE}"/run-*; do
    [ -d "$d" ] || continue
    repo=${d##*/run-}
    grep -qxF "$repo" <(grep -vE '^[[:space:]]*(#|$)' "$MANIFEST" | tr -d ' \t') \
      || warn "map run-${repo} staat niet in het manifest (bewust niet hersteld?)"
  done
fi

## 5. timers ----------------------------------------------------------------
head_ "5. user-timers"
if ! timers=$(systemctl --user list-timers --all --no-legend 'runner-gc*' 'run-gc*' 2>&1); then
  warn "kon de user-timers niet uitlezen (geen user-bus?): $(printf '%s' "$timers" | head -1)"
else
  for t in runner-gc.timer runner-gc-tools.timer run-gc.timer; do
    line=$(printf '%s\n' "$timers" | grep -E "[[:space:]]${t}[[:space:]]" | head -1 || true)
    if [ -z "$line" ]; then
      bad "${t}: bestaat niet"
    else
      # kolom 1-3 zijn NEXT/LEFT/LAST; een lege NEXT ("-" of "n/a") betekent niet ingepland
      next=$(printf '%s' "$line" | awk '{print $1" "$2" "$3}')
      case "$next" in
        "-"*|"n/a"*) bad "${t}: geen volgende elapse (niet ingepland)" ;;
        *)    ok "${t}: volgende elapse ${next}" ;;
      esac
    fi
  done
fi

## 6. drift: gedocumenteerde PATH / GPU-omgeving ----------------------------
head_ "6. drift in de gedocumenteerde omgeving (melding, geen fout)"
missing_path=""
IFS=':' read -r -a parts <<< "$DOC_PATH"
for p in "${parts[@]}"; do
  [ -d "$p" ] || missing_path="${missing_path} ${p}"
done
if [ -n "$missing_path" ]; then
  drift "PATH-delen uit deploy/install-services.sh die hier niet bestaan:${missing_path}"
  drift "  -> dat is host-drift, geen poolfout: het huidige .path is dan mogelijk de juiste"
else
  ok "alle gedocumenteerde PATH-delen bestaan"
fi
[ -d "$GPU_VENV" ] && ok "GPU-venv aanwezig (${GPU_VENV})" \
  || drift "GPU-venv ontbreekt (${GPU_VENV}) — de GPU-drop-in verwijst ernaar; alleen relevant als projecten die venv verwachten"

## samenvatting -------------------------------------------------------------
head_ "samenvatting"
printf '  FAIL: %d   WARN: %d   DRIFT: %d\n' "$FAILS" "$WARNS" "$DRIFTS"

if [ "$FAILS" -gt 0 ]; then
  echo "RESULT: FAIL — de pool is niet in de gedocumenteerde staat"
  exit 1
fi
if [ "$WARNS" -gt 0 ]; then
  if [ "$STRICT" -eq 1 ]; then
    echo "RESULT: FAIL — ${WARNS} waarschuwing(en) en --strict staat aan"
    exit 1
  fi
  echo "RESULT: OK met ${WARNS} waarschuwing(en) — gebruik --strict om die fataal te maken"
  exit 0
fi
echo "RESULT: OK — pool in de gedocumenteerde staat"
