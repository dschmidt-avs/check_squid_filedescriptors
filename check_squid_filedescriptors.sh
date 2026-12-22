#!/bin/bash
# =============================================================================
#  check_squid_filedescriptors.sh
#
#  Monitoring-Plugin (Monitoring Plugins Development Guidelines) fuer den
#  openITCOCKPIT Monitoring Agent als Custom Check.
#
#  Ueberwacht die Anzahl der aktuell belegten Dateideskriptoren (File
#  Descriptors) der Squid-Prozesse gegen das konfigurierte Maximum:
#
#      max_filedescriptors <n>   in   /etc/squid/squid.conf   ==   100 %
#
#      >= 80 %   ->  WARNING   (Exit 1)
#      >= 90 %   ->  CRITICAL  (Exit 2)
#
#  Der Text "OK"/"WARNING"/"CRITICAL" wird bewusst NICHT ausgegeben - der
#  Zustand wird von openITCOCKPIT anhand des Return-Codes gesetzt.
#
#  Messquellen
#    Limit    : "max_filedescriptors" aus der squid.conf.
#               Ist die Direktive nicht gesetzt, gilt laut Squid-Dokumentation
#               das Soft-Limit des Prozesses (ulimit -n); dieses wird aus
#               /proc/<pid>/limits gelesen. Ebenso ab Squid 8, wo die
#               Direktive entfernt wurde.
#    Belegung : Anzahl der Eintraege in /proc/<pid>/fd des jeweiligen
#               Squid-Prozesses. Das Limit gilt pro Prozess, deshalb wird der
#               am staerksten belegte Squid-Prozess bewertet (bei "workers N"
#               also der vollste Worker).
#
#  Exit-Codes: 0 = OK | 1 = WARNING | 2 = CRITICAL | 3 = UNKNOWN
# =============================================================================

set -u
set -o pipefail

VERSION="1.0.0"
PROGNAME="${0##*/}"

STATE_OK=0
STATE_WARNING=1
STATE_CRITICAL=2
STATE_UNKNOWN=3

SQUID_CONF="${SQUID_CONF:-/etc/squid/squid.conf}"
PROC_ROOT="${PROC_ROOT:-/proc}"
WARN_PCT="${WARN_PCT:-80}"
CRIT_PCT="${CRIT_PCT:-90}"
MISSING_STATE="${MISSING_STATE:-unknown}"
FALLBACK_LIMIT="${FALLBACK_LIMIT:-1024}"

usage() {
    cat <<EOF
${PROGNAME} ${VERSION} - ueberwacht die Dateideskriptor-Auslastung von Squid

Aufruf: ${PROGNAME} [-f squid.conf] [-w prozent] [-c prozent] [-m zustand] [-h] [-V]

  -f PFAD   Pfad zur squid.conf              (Standard: ${SQUID_CONF})
  -w PROZ   Warning-Schwelle in Prozent      (Standard: ${WARN_PCT})
  -c PROZ   Critical-Schwelle in Prozent     (Standard: ${CRIT_PCT})
  -m ZUST   Zustand, wenn kein Squid-Prozess laeuft:
            unknown | warning | critical | ok (Standard: ${MISSING_STATE})
  -h        Diese Hilfe
  -V        Version ausgeben

Umgebungsvariablen: SQUID_CONF, WARN_PCT, CRIT_PCT, MISSING_STATE,
                    PROC_ROOT (nur fuer Tests), FALLBACK_LIMIT

Exit-Codes: 0 = OK, 1 = WARNING, 2 = CRITICAL, 3 = UNKNOWN
EOF
}

# --- Hilfsfunktionen ---------------------------------------------------------

# Zustandsname -> Return-Code
state_from_name() {
    case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
        ok)            printf '0' ;;
        warning|warn)  printf '1' ;;
        critical|crit) printf '2' ;;
        unknown|unk)   printf '3' ;;
        *)             return 1 ;;
    esac
}

# Ganzzahl 1..100?
is_percent() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$1" -ge 1 ] && [ "$1" -le 100 ]
}

# Schwellenwert = kleinster ganzzahliger Wert >= pct % von limit (aufgerundet)
threshold() {
    printf '%d' $(( ($1 * $2 + 99) / 100 ))
}

# Prozentwert mit einer Nachkommastelle, rein ganzzahlig berechnet
percent_x10() {
    local used="$1" limit="$2" x
    if [ "$limit" -le 0 ]; then
        printf '0.0'
        return
    fi
    x=$(( used * 1000 / limit ))
    printf '%d.%d' $(( x / 10 )) $(( x % 10 ))
}

# Letzten aktiven "max_filedescriptors <n>"-Eintrag aus der squid.conf lesen.
# Kommentarzeilen (z. B. "#TAG: max_filedescriptors") werden ignoriert.
# Sind mehrere Direktiven gesetzt, gewinnt die letzte - genau wie bei Squid.
read_conf_limit() {
    local conf="$1" line value=""
    [ -r "$conf" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        # Kommentarzeile oder Leerzeile -> ueberspringen
        case "$line" in
            *[![:space:]]*) ;;
            *) continue ;;
        esac
        if [[ "$line" =~ ^[[:space:]]*# ]]; then
            continue
        fi
        # max_filedescriptors ist der Nachfolger der alten Direktive max_filedesc
        if [[ "$line" =~ ^[[:space:]]*(max_filedescriptors|max_filedesc)[[:space:]]+([0-9]+) ]]; then
            value="${BASH_REMATCH[2]}"
        fi
    done < "$conf"
    [ -n "$value" ] || return 1
    printf '%s' "$value"
}

# "squid", "squid-1", "(squid-2)", "squid: worker" -> echte Squid-Prozesse
is_squid_name() {
    case "$1" in
        squid|squid[-_:]*) return 0 ;;
        *) return 1 ;;
    esac
}

# Hinweis: bewusst nur Bash-Builtins (read/Parameter-Expansion) statt cat/head/tr
# - sonst entstehen beim Scannen aller PIDs mehrere Forks pro Prozess.
is_squid_pid() {
    local pid="$1" name=""
    read -r name < "${PROC_ROOT}/${pid}/comm" 2>/dev/null || true
    name="${name##*/}"
    name="${name#(}"
    name="${name%)}"
    if [ -n "$name" ] && is_squid_name "$name"; then
        return 0
    fi
    # Fallback: Squid setzt seinen Prozess-Titel um (argv[0])
    name=""
    IFS= read -r -d '' name < "${PROC_ROOT}/${pid}/cmdline" 2>/dev/null || true
    name="${name##*/}"
    name="${name#(}"
    name="${name%)}"
    if [ -n "$name" ] && is_squid_name "$name"; then
        return 0
    fi
    return 1
}

find_squid_pids() {
    local d pid
    for d in "${PROC_ROOT}"/[0-9]*; do
        [ -d "$d" ] || continue
        pid="${d##*/}"
        [ "$pid" = "$$" ] && continue
        [ "$pid" = "$PPID" ] && continue
        if is_squid_pid "$pid"; then
            printf '%s\n' "$pid"
        fi
    done
}

# Soft-Limit "Max open files" des Prozesses
read_soft_limit() {
    local f="${PROC_ROOT}/$1/limits" v
    [ -r "$f" ] || return 1
    v="$(awk '$1=="Max" && $2=="open" && $3=="files" {print $4; exit}' "$f" 2>/dev/null)"
    case "$v" in
        ''|*[!0-9]*) return 1 ;;
    esac
    printf '%s' "$v"
}

# Anzahl offener Dateideskriptoren des Prozesses
#   0 = ok, 1 = Verzeichnis fehlt, 2 = keine Leserechte
count_fds() {
    local dir="${PROC_ROOT}/$1/fd"
    local -a entries=()
    [ -d "$dir" ] || return 1
    [ -r "$dir" ] || return 2
    shopt -s nullglob
    entries=("$dir"/*)
    shopt -u nullglob
    printf '%s' "${#entries[@]}"
}

# --- Optionen ----------------------------------------------------------------

while getopts ":f:w:c:m:hV" opt; do
    case "$opt" in
        f) SQUID_CONF="$OPTARG" ;;
        w) WARN_PCT="$OPTARG" ;;
        c) CRIT_PCT="$OPTARG" ;;
        m) MISSING_STATE="$OPTARG" ;;
        h) usage; exit "$STATE_OK" ;;
        V) printf '%s %s\n' "$PROGNAME" "$VERSION"; exit "$STATE_OK" ;;
        \?) printf 'UNKNOWN - unbekannte Option: -%s\n' "$OPTARG"; usage >&2; exit "$STATE_UNKNOWN" ;;
        :)  printf 'UNKNOWN - Option -%s benoetigt ein Argument\n' "$OPTARG"; usage >&2; exit "$STATE_UNKNOWN" ;;
    esac
done
shift $((OPTIND - 1))

if ! is_percent "$WARN_PCT" || ! is_percent "$CRIT_PCT"; then
    printf 'UNKNOWN - Schwellen muessen ganze Zahlen von 1 bis 100 sein (w=%s c=%s)\n' "$WARN_PCT" "$CRIT_PCT"
    exit "$STATE_UNKNOWN"
fi
if [ "$WARN_PCT" -ge "$CRIT_PCT" ]; then
    printf 'UNKNOWN - Warning-Schwelle (%s%%) muss kleiner als Critical-Schwelle (%s%%) sein\n' "$WARN_PCT" "$CRIT_PCT"
    exit "$STATE_UNKNOWN"
fi
MISSING_RC="$(state_from_name "$MISSING_STATE")" || {
    printf 'UNKNOWN - ungueltiger Wert fuer -m/--missing: %s (erlaubt: unknown, warning, critical, ok)\n' "$MISSING_STATE"
    exit "$STATE_UNKNOWN"
}

# --- Konfiguriertes Limit ----------------------------------------------------

conf_limit=""
if [ -r "$SQUID_CONF" ]; then
    conf_limit="$(read_conf_limit "$SQUID_CONF")" || conf_limit=""
fi
# "max_filedescriptors 0" bedeutet bei Squid "OS-Limit verwenden"
case "$conf_limit" in
    ''|0) conf_limit="" ;;
esac

# --- Squid-Prozesse einlesen -------------------------------------------------

pids=()
while IFS= read -r _line; do
    [ -n "$_line" ] && pids+=("$_line")
done < <(find_squid_pids)

if [ "${#pids[@]}" -eq 0 ]; then
    printf 'Squid Filedeskriptoren: kein laufender Squid-Prozess gefunden (Prozessname "squid") [squid.conf: %s]\n' "$SQUID_CONF"
    exit "$MISSING_RC"
fi

worst_used=-1
worst_pid=""
worst_soft=""
total=0
counted=0
denied=0

for pid in "${pids[@]}"; do
    used="$(count_fds "$pid")"
    rc=$?
    if [ "$rc" -ne 0 ]; then
        denied=$((denied + 1))
        continue
    fi
    counted=$((counted + 1))
    total=$((total + used))
    if [ "$used" -gt "$worst_used" ]; then
        worst_used="$used"
        worst_pid="$pid"
        worst_soft="$(read_soft_limit "$pid")" || worst_soft=""
    fi
done

if [ "$counted" -eq 0 ]; then
    printf 'Squid Filedeskriptoren: keine Leserechte auf %s/<pid>/fd (%d Squid-Prozess(e) gefunden) - der Check muss als root laufen\n' \
        "$PROC_ROOT" "${#pids[@]}"
    exit "$STATE_UNKNOWN"
fi
[ "$worst_used" -lt 0 ] && worst_used=0

# --- Wirksames Limit bestimmen ----------------------------------------------
# 1. max_filedescriptors aus der squid.conf  (= 100 %, wie gefordert)
# 2. sonst Soft-Limit des Prozesses (Squid-Standard, wenn nichts gesetzt ist)
# 3. sonst Fallback

if [ -n "$conf_limit" ]; then
    limit="$conf_limit"
    limit_src="squid.conf: max_filedescriptors ${conf_limit}"
elif [ -n "$worst_soft" ]; then
    limit="$worst_soft"
    limit_src="OS-Soft-Limit (ulimit -n), Direktive nicht gesetzt"
else
    limit="$FALLBACK_LIMIT"
    limit_src="Fallback (Limit nicht ermittelbar)"
fi

mismatch=""
if [ -n "$conf_limit" ] && [ -n "$worst_soft" ] && [ "$worst_soft" -lt "$conf_limit" ]; then
    limit="$worst_soft"
    mismatch="squid.conf fordert ${conf_limit}, der Prozess laeuft aber nur mit Soft-Limit ${worst_soft} - wirksames Limit ${worst_soft} verwendet"
fi

warn="$(threshold "$limit" "$WARN_PCT")"
crit="$(threshold "$limit" "$CRIT_PCT")"
[ "$warn" -lt 1 ] && warn=1
[ "$crit" -le "$warn" ] && crit=$((warn + 1))

pct="$(percent_x10 "$worst_used" "$limit")"

if [ "$worst_used" -ge "$crit" ]; then
    rc="$STATE_CRITICAL"
elif [ "$worst_used" -ge "$warn" ]; then
    rc="$STATE_WARNING"
else
    rc="$STATE_OK"
fi

# --- Ausgabe ----------------------------------------------------------------

text="Squid Filedeskriptoren: ${worst_used}/${limit} belegt (${pct}%)"
case "$rc" in
    "$STATE_CRITICAL") text="${text} - kritische Schwelle ${CRIT_PCT}% (${crit}) erreicht" ;;
    "$STATE_WARNING")  text="${text} - Warnschwelle ${WARN_PCT}% (${warn}) erreicht" ;;
    *)                 text="${text} - Warnung ab ${warn} (${WARN_PCT}%), Critical ab ${crit} (${CRIT_PCT}%)" ;;
esac

notes="Limit: ${limit_src}"
[ -n "$worst_pid" ] && notes="${notes}, PID ${worst_pid}"
[ "${#pids[@]}" -gt 1 ] && notes="${notes}, ${#pids[@]} Prozesse"
[ -n "$mismatch" ] && notes="${notes}; ${mismatch}"
[ "$denied" -gt 0 ] && notes="${notes}; ${denied} Prozess(e) nicht lesbar"

perf="fds_used=${worst_used};${warn};${crit};0;${limit}"
perf="${perf} fds_pct=${pct};${WARN_PCT};${CRIT_PCT};0;100"
perf="${perf} fds_sum=${total}"
perf="${perf} procs=${#pids[@]}"

printf '%s [%s] | %s\n' "$text" "$notes" "$perf"
exit "$rc"
