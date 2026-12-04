#!/usr/bin/env bash
#
# runner-gc.sh — periodieke, conservatieve opruiming van de self-hosted runners.
#
# Doel: ruimte terugwinnen die zich opstapelt zonder ooit lopend werk te raken.
# Standaard is dit een DRY RUN: er wordt alleen gerapporteerd. Met --apply wordt
# er daadwerkelijk verwijderd.
#
# VEILIGHEIDSMODEL (in deze volgorde):
#   1. Per runner wordt de GitHub-API gevraagd of hij BUSY is. Busy, onbekend of
#      API-fout => die runner wordt volledig overgeslagen (fail-safe).
#   2. Elke klasse heeft een leeftijdsdrempel. Iets dat net is aangemaakt (een
#      net gestartte job, een net gestagede update) valt daarom nooit binnen het
#      bereik, ook al klopt de busy-check op dat moment niet meer.
#   3. Oude runner-versies worden alleen verwijderd als ze niet het doel van de
#      `bin`/`externals`-symlinks zijn. Die symlinks wijzen naar de draaiende
#      versie; al het andere is per definitie ongebruikt.
#   4. Vaste bestanden (.runner, .credentials*, .path, svc.sh, runsvc.sh, .service)
#      worden nooit aangeraakt; alleen de hieronder genoemde paden.
#   5. Docker: uitsluitend DANGLING images en build-cache, beide ouder dan een
#      dag (--filter until=24h).
#      Getagde images blijven staan, ook als ze niet door een container gebruikt
#      worden — een andere agent kan ze nodig hebben.
#
# Gebruik:
#   bin/runner-gc.sh                # dry run, rapporteert wat weg zou kunnen
#   bin/runner-gc.sh --apply        # echt opruimen
#   bin/runner-gc.sh --apply --tools  # ook de tool-cache (kost re-download)
#
set -euo pipefail

APPLY=0
TOOLS=0
DIAG_DAYS=${DIAG_DAYS:-3}
UPDATE_DAYS=${UPDATE_DAYS:-1}
REPO_HOURS=${REPO_HOURS:-6}
OLDVER_DAYS=${OLDVER_DAYS:-1}
TOOL_DAYS=${TOOL_DAYS:-14}

for arg in "$@"; do
  case "$arg" in
    --apply) APPLY=1 ;;
    --tools) TOOLS=1 ;;
    --help|-h) sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "onbekende optie: $arg" >&2; exit 2 ;;
  esac
done

ORG="m0nklabs"
PERSONAL="m0nk111"
DIRS=(
  /home/flip/github-action-runners/actions-runner-1
  /home/flip/github-action-runners/actions-runner-2
  /home/flip/github-action-runners/actions-runner-3
  /home/flip/github-action-runners/actions-runner-4
)
for d in /home/flip/github-action-runners-m0nk111/run-*; do
  [ -d "$d" ] && DIRS+=("$d")
done

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

# Ruimt een pad op (of meet het in dry run) en print de opbrengst in bytes.
reclaim() {  # reclaim <pad> <reden>
  local path=$1 why=$2
  [ -e "$path" ] || return 0
  local bytes
  bytes=$(du -sb "$path" 2>/dev/null | cut -f1 || echo 0)
  if [ "$APPLY" -eq 1 ]; then
    if rm -rf --one-file-system -- "$path" 2>/dev/null; then
      log "  verwijderd: $path ($(numfmt --to=iec --suffix=B "$bytes" 2>/dev/null || echo "${bytes}B")) — $why"
      echo "$bytes" >> "$TOTAL_FILE"
    else
      log "  OVERGESLAGEN (rm faalde): $path — $why"
    fi
  else
    log "  zou verwijderen: $path ($(numfmt --to=iec --suffix=B "$bytes" 2>/dev/null || echo "${bytes}B")) — $why"
    echo "$bytes" >> "$TOTAL_FILE"
  fi
}

TOTAL_FILE=$(mktemp)
trap 'rm -f "$TOTAL_FILE"' EXIT

# Busy-status per runner uit de GitHub-API. Geeft "true"/"false"/"unknown".
busy_state() {  # busy_state <runner-dir-basename> -> true|false|unregistered|unknown
  local base=$1 out="" raw="" call_ok=1
  case "$base" in
    actions-runner-*)
      # De map heet actions-runner-N, de runner in de API m0nklabs-runner-N.
      local rname="m0nklabs-runner-${base#actions-runner-}"
      # De exitstatus van gh moet apart worden opgevangen: in een pijp met head
      # is $? altijd 0, en dan zou een API-fout op "niet geregistreerd" lijken.
      if raw=$(gh api "orgs/${ORG}/actions/runners" --paginate -q \
        ".runners[] | select(.name == \"${rname}\") | .busy" 2>/dev/null); then
        call_ok=0
        out=$(printf '%s\n' "$raw" | head -1)
      fi
      ;;
    run-*)
      local repo=${base#run-}
      if raw=$(gh api "repos/${PERSONAL}/${repo}/actions/runners" --paginate -q \
        ".runners[] | select(.name == \"${PERSONAL}-${repo}-runner\") | .busy" 2>/dev/null); then
        call_ok=0
        out=$(printf '%s\n' "$raw" | head -1)
      fi
      ;;
    *) echo unknown; return ;;
  esac
  case "$out" in
    true)  echo true ;;
    false) echo false ;;
    "")
      # Leeg antwoord. Slaagde de call, dan staat deze runner niet in de lijst: dat
      # is een feit en geen twijfel — op een niet-geregistreerde runner kan geen
      # job lopen. Een mislukte call blijft "unknown".
      if [ "$call_ok" -eq 0 ]; then
        echo unregistered
      else
        echo unknown
      fi
      ;;
    *)
      # Onverwachte, niet-lege waarde (bijv. `null` als busy in het antwoord). Dat
      # is geen bewijs van afwezigheid, dus overslaan zoals voorheen.
      echo unknown
      ;;
  esac
}

# Loopt er nog een service voor deze runner-map? Nodig om een dode installatie te
# onderscheiden van eentje waar de service nog zijn best doet. Let op: een
# achtergebleven unit-FILE zegt niets — die is bij een dode runner `disabled` en
# `inactive`. Alleen `is-active` telt. Bij twijfel of fout: "actief" teruggeven,
# dus nooit valselijks "dood".
runner_service_active() {  # runner_service_active <runner-dir-basename>
  local base=$1 unit rc
  case "$base" in
    actions-runner-*) unit="actions.runner.m0nklabs.m0nklabs-runner-${base#actions-runner-}.service" ;;
    run-*)            unit="actions.runner.${PERSONAL}-${base#run-}.${PERSONAL}-${base#run-}-runner.service" ;;
    *) return 0 ;;
  esac
  systemctl is-active --quiet "$unit" 2>/dev/null
  rc=$?
  case "$rc" in
    0)   return 0 ;;   # actief
    3|4) return 1 ;;   # inactive / geen zo'n unit
    *)   return 0 ;;   # systemd gaf een andere fout: niet opruimen op een gok
  esac
}

# Waarom deze tellers: een pass waarin alle runners bezet waren ruimt niets op,
# maar meldde tot nu toe hetzelfde "vrijgemaakt: 0B" als een nacht zonder nieuw
# afval. Zonder onderscheid is een gemiste opruiming onzichtbaar (issue #10).
SKIPPED_BUSY=0      # overgeslagen door de busy-poort: er liep werk
SKIPPED_UNKNOWN=0   # overgeslagen omdat de busy-status niet op te halen was
PROCESSED=0         # runners die daadwerkelijk gecontroleerd zijn
DOCKER_RAN=0        # docker heeft in deze pass opgeruimd (los van de busy-poort)
UNREGISTERED=0      # mappen waarvan de runner niet meer bij GitHub geregistreerd staat

log "runner-gc start (mode=$([ "$APPLY" -eq 1 ] && echo apply || echo dry-run), tools=$TOOLS)"

for dir in "${DIRS[@]}"; do
  [ -d "$dir" ] || continue
  base=$(basename "$dir")
  busy=$(busy_state "$base")
  if [ "$busy" = "unregistered" ]; then
    # Niet geregistreerd: er kan geen job lopen, dus de busy-poort hoeft niet te
    # blokkeren. De leeftijdsdrempels bepalen nog steeds wat er binnen dit pad
    # opgeruimd mag worden.
    UNREGISTERED=$((UNREGISTERED + 1))
    if runner_service_active "$base"; then
      log "$base: niet geregistreerd bij GitHub, maar de service is nog actief — controleren"
    else
      log "$base: LET OP — geen systemd-unit én niet geregistreerd: dode installatie; opruimen of de map verwijderen is een operator-beslissing (AGENTS.md regel 5)"
    fi
  elif [ "$busy" != "false" ]; then
    log "$base: OVERGESLAGEN (busy=$busy) — runner kan werk hebben"
    case "$busy" in
      true) SKIPPED_BUSY=$((SKIPPED_BUSY + 1)) ;;
      *)    SKIPPED_UNKNOWN=$((SKIPPED_UNKNOWN + 1)) ;;
    esac
    continue
  else
    log "$base: idle, controleren"
  fi
  PROCESSED=$((PROCESSED + 1))

  # 1. Oude runner-versies. De draaiende versie is het doel van de symlinks.
  cur_bin=$(readlink -f "$dir/bin" 2>/dev/null || true)
  cur_ext=$(readlink -f "$dir/externals" 2>/dev/null || true)
  if [ -n "$cur_bin" ] && [ -n "$cur_ext" ]; then
    for v in "$dir"/bin.* "$dir"/externals.*; do
      [ -d "$v" ] || continue
      case "$(readlink -f "$v")" in
        "$cur_bin"|"$cur_ext") continue ;;   # de draaiende versie
      esac
      # Een net gestagede update heeft een verse mtime; die respecteren we.
      if [ -n "$(find "$v" -maxdepth 0 -mtime +"$OLDVER_DAYS" 2>/dev/null)" ]; then
        reclaim "$v" "oude runner-versie"
      fi
    done
  fi

  # 2. Update-staging. Na een geslaagde update blijft dit als rommel staan.
  if [ -d "$dir/_work/_update" ] && \
     [ -n "$(find "$dir/_work/_update" -maxdepth 0 -mtime +"$UPDATE_DAYS" 2>/dev/null)" ]; then
    reclaim "$dir/_work/_update" "update-staging van een eerdere run"
  fi

  # 3. Diagnostiek-logs: ouder dan N dagen, en nooit het nieuwste bestand.
  #    Gebatcht: één find, geen du per bestand (scheelt ~25 s per runner).
  if [ -d "$dir/_diag" ]; then
    newest=$(find "$dir/_diag" -maxdepth 1 -type f -printf '%T@ %p\n' 2>/dev/null | sort -n | tail -1 | cut -d' ' -f2- || true)
    mapfile -t old_logs < <(find "$dir/_diag" -maxdepth 1 -type f -mtime +"$DIAG_DAYS" 2>/dev/null)
    # het nieuwste bestand valt nooit binnen het bereik
    sel=()
    for f in "${old_logs[@]}"; do
      [ -n "$f" ] || continue
      [ "$f" = "$newest" ] && continue
      sel+=("$f")
    done
    if [ "${#sel[@]}" -gt 0 ]; then
      bytes=$(find "${sel[@]}" -maxdepth 0 -printf '%s\n' 2>/dev/null | awk '{s+=$1} END {print s+0}' || true)
      bytes=${bytes:-0}
      if [ "$APPLY" -eq 1 ]; then
        find "${sel[@]}" -maxdepth 0 -type f -delete 2>/dev/null || true
        log "  verwijderd: ${#sel[@]} _diag-logs ouder dan ${DIAG_DAYS} dagen ($(numfmt --to=iec --suffix=B "$bytes" 2>/dev/null || echo "${bytes}B"))"
      else
        log "  zou verwijderen: ${#sel[@]} _diag-logs ouder dan ${DIAG_DAYS} dagen ($(numfmt --to=iec --suffix=B "$bytes" 2>/dev/null || echo "${bytes}B"))"
      fi
      echo "$bytes" >> "$TOTAL_FILE"
    fi
  fi

  # 4. Repo-checkouts die een job heeft laten liggen (crash/cancel).
  if [ -d "$dir/_work" ]; then
    for w in "$dir/_work"/*; do
      [ -d "$w" ] || continue
      case "$(basename "$w")" in
        _tool|_actions|_update|_update.sh|_PipelineMapping|_temp) continue ;;
      esac
      if [ -n "$(find "$w" -maxdepth 0 -mmin +$((REPO_HOURS * 60)) 2>/dev/null)" ]; then
        reclaim "$w" "checkout ouder dan ${REPO_HOURS} uur"
      fi
    done
  fi

  # 5. Tool-cache: alleen op verzoek, en alleen echt oude entries.
  if [ "$TOOLS" -eq 1 ] && [ -d "$dir/_work/_tool" ]; then
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      reclaim "$f" "tool-cache ouder dan ${TOOL_DAYS} dagen"
    done < <(find "$dir/_work/_tool" -mindepth 1 -maxdepth 1 -mtime +"$TOOL_DAYS" 2>/dev/null)
  fi
done

# 6. Docker: alleen dangling images en oude build-cache. Nooit getagde images.
if command -v docker >/dev/null 2>&1; then
  # Let op: elke substitutie hier krijgt `|| true`. Een docker-daemon die even
  # niet antwoordt mag de opruiming niet laten afbreken (set -euo pipefail).
  dangling=$(docker images -q --filter dangling=true --filter until=24h 2>/dev/null | wc -l || true)
  dangling=${dangling:-0}
  if [ "$dangling" -gt 0 ] 2>/dev/null; then
    if [ "$APPLY" -eq 1 ]; then
      freed=$(docker image prune -f --filter until=24h 2>/dev/null | tail -1 || true)
      DOCKER_RAN=1
      log "docker: ${dangling} dangling image(s) ouder dan 24h opgeruimd — ${freed:-ok}"
    else
      log "docker: zou ${dangling} dangling image(s) ouder dan 24h opruimen"
    fi
  fi
  if [ "$APPLY" -eq 1 ]; then
    docker builder prune -f --filter until=24h >/dev/null 2>&1 || true
    DOCKER_RAN=1
  else
    log "docker: zou build-cache ouder dan 24h opruimen"
  fi
fi

total=$(awk '{s+=$1} END {print s+0}' "$TOTAL_FILE")
skips=""
[ "$SKIPPED_BUSY" -gt 0 ] && skips="${skips} — ${SKIPPED_BUSY} runner(s) overgeslagen: bezet"
[ "$SKIPPED_UNKNOWN" -gt 0 ] && skips="${skips} — ${SKIPPED_UNKNOWN} runner(s) overgeslagen: status onbekend"
[ "$UNREGISTERED" -gt 0 ] && skips="${skips} — ${UNREGISTERED} niet (meer) geregistreerd"
log "klaar — $([ "$APPLY" -eq 1 ] && echo 'vrijgemaakt' || echo 'potentieel vrij te maken'): $(numfmt --to=iec --suffix=B "$total" 2>/dev/null || echo "${total}B")${skips}"

# Een pass zonder één vrije runner heeft geen runner-mappen opgeruimd. Dat is geen
# fout (de busy-poort doet zijn werk), maar het mag niet als een gewone 0B-nacht
# lezen. Bewust toegespitst op de runner-mappen: de docker-opruiming onderaan hangt
# níet van de busy-poort af en kan dus wél iets hebben opgeruimd.
if [ "$PROCESSED" -eq 0 ] && [ "$((SKIPPED_BUSY + SKIPPED_UNKNOWN))" -gt 0 ]; then
  if [ "$DOCKER_RAN" -eq 1 ]; then
    log "LET OP: geen enkele runner was vrij — de runner-mappen zijn niet opgeruimd (docker liep wel, zie hierboven); de volgende poging loopt vanzelf (meerdere attempts per nacht)"
  else
    log "LET OP: geen enkele runner was vrij — de runner-mappen zijn niet opgeruimd; de volgende poging loopt vanzelf (meerdere attempts per nacht)"
  fi
fi