#!/bin/bash
# =============================================================================
#  check_squid_filedescriptors.sh
#
#  Copyright (C) 2015-2025  it-novum GmbH
#  Copyright (C) 2025-today AVENDIS GmbH
#
#  This file is licensed under the terms of the openITCOCKPIT Enterprise
#  Edition license agreement. The license agreement and license key were
#  sent with the order confirmation.
#
#  Custom check for the openITCOCKPIT monitoring agent. It monitors the file
#  descriptors currently held by the Squid processes against the configured
#  maximum:
#
#      max_filedescriptors <n>   in   /etc/squid/squid.conf   ==   100 %
#
#      >= 80 %   ->  WARNING   (exit 1)
#      >= 90 %   ->  CRITICAL  (exit 2)
#
#  The words "OK"/"WARNING"/"CRITICAL" are deliberately not part of the text:
#  the monitoring agent reports the state to openITCOCKPIT from the return
#  code, a prefix would only duplicate it in the web interface.
#
#  Data sources
#    Limit : "max_filedescriptors" from squid.conf, following include
#            directives. If the directive is not set, the soft limit of the
#            process applies (ulimit -n), read from /proc/<pid>/limits. Same
#            for Squid 8, where the directive was removed.
#    Usage : number of entries in /proc/<pid>/fd of each Squid process. The
#            limit is per process, so the busiest Squid process is evaluated
#            (with "workers N" that is the fullest worker).
#
#  Exit codes: 0 = OK | 1 = WARNING | 2 = CRITICAL | 3 = UNKNOWN
# =============================================================================

set -u
set -o pipefail

VERSION="1.2.0"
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
${PROGNAME} ${VERSION} - monitors the file descriptor usage of Squid

Usage: ${PROGNAME} [options]

  -f, --config PATH    Path to squid.conf            (default: ${SQUID_CONF})
  -w, --warning PCT    Warning threshold in percent  (default: ${WARN_PCT})
  -c, --critical PCT   Critical threshold in percent (default: ${CRIT_PCT})
  -m, --missing STATE  State if no Squid process runs:
                       unknown | warning | critical | ok (default: ${MISSING_STATE})
  -h, --help           Show this help
  -V, --version        Show version

Long options may also be written as --option=value.

Environment variables: SQUID_CONF, WARN_PCT, CRIT_PCT, MISSING_STATE,
                      PROC_ROOT (tests only), FALLBACK_LIMIT

Exit codes: 0 = OK, 1 = WARNING, 2 = CRITICAL, 3 = UNKNOWN
EOF
}

# --- Helpers -----------------------------------------------------------------

# Print the plugin output and exit with the given state.
# emit <return code> <text> [notes] [perfdata]
emit() {
    local rc="$1" text="$2" notes="${3:-}" perf="${4:-}" line
    line="$text"
    if [ -n "$notes" ] && [ -n "$perf" ]; then
        line="${line} [${notes}] | ${perf}"
    fi
    printf '%s\n' "$line"
    exit "$rc"
}

# State name -> return code
state_from_name() {
    case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
        ok)            printf '0' ;;
        warning|warn)  printf '1' ;;
        critical|crit) printf '2' ;;
        unknown|unk)   printf '3' ;;
        *)             return 1 ;;
    esac
}

# Integer 1..100?
is_percent() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$1" -ge 1 ] && [ "$1" -le 100 ]
}

# Strip leading zeros. Bash arithmetic reads "080" as an invalid octal number,
# which would silently drop the threshold and leave the perfdata empty.
normalize_percent() {
    printf '%d' $((10#$1))
}

# Threshold = smallest integer >= pct % of limit (rounded up)
threshold() {
    printf '%d' $(( ($1 * $2 + 99) / 100 ))
}

# Percentage with one decimal, calculated with integers only
percent_x10() {
    local used="$1" limit="$2" x
    if [ "$limit" -le 0 ]; then
        printf '0.0'
        return
    fi
    x=$(( used * 1000 / limit ))
    printf '%d.%d' $(( x / 10 )) $(( x % 10 ))
}

# Read the effective "max_filedescriptors <n>" from squid.conf.
# Comment lines (e.g. "#TAG: max_filedescriptors") are ignored and the last
# directive wins - exactly like in Squid itself. include directives are
# followed the way Squid does it: a list of files, wildcards, and nesting up to
# 16 levels. Relative include paths are resolved against the including file.
read_conf_limit() {
    local conf="$1" depth="${2:-0}" line value="" inc f v dir
    [ "$depth" -le 16 ] || return 1
    [ -r "$conf" ] || return 1
    dir="$(dirname "$conf")"
    while IFS= read -r line || [ -n "$line" ]; do
        # Skip blank and comment lines
        case "$line" in
            *[![:space:]]*) ;;
            *) continue ;;
        esac
        if [[ "$line" =~ ^[[:space:]]*# ]]; then
            continue
        fi
        # include <file> [<file> ...] - quoting and wildcards are allowed
        if [[ "$line" =~ ^[[:space:]]*include[[:space:]]+(.+)$ ]]; then
            inc="${BASH_REMATCH[1]%%#*}"
            inc="${inc//\"/}"
            # shellcheck disable=SC2086  # word splitting and wildcards are intended
            for f in $inc; do
                case "$f" in
                    /*) ;;
                    *)  f="${dir}/${f}" ;;
                esac
                [ -r "$f" ] || continue
                v="$(read_conf_limit "$f" $((depth + 1)))" && value="$v"
            done
            continue
        fi
        # max_filedescriptors is the successor of the old max_filedesc
        if [[ "$line" =~ ^[[:space:]]*(max_filedescriptors|max_filedesc)[[:space:]]+([0-9]+) ]]; then
            value="${BASH_REMATCH[2]}"
        fi
    done < "$conf"
    [ -n "$value" ] || return 1
    printf '%s' "$value"
}

# "squid", "squid-1", "(squid-2)", "squid: worker" -> real Squid processes
is_squid_name() {
    case "$1" in
        squid|squid[-_:]*) return 0 ;;
        *) return 1 ;;
    esac
}

# Note: only bash builtins (read/parameter expansion) instead of cat/head/tr,
# otherwise scanning all PIDs would fork several times per process.
# The redirections are wrapped in a group: a process that exits between scan
# and read would otherwise print "No such file or directory" to stderr, and
# stderr ends up in the plugin output of the agent.
is_squid_pid() {
    local pid="$1" name=""
    { read -r name < "${PROC_ROOT}/${pid}/comm"; } 2>/dev/null || true
    name="${name##*/}"
    name="${name#(}"
    name="${name%)}"
    if [ -n "$name" ] && is_squid_name "$name"; then
        return 0
    fi
    # Fallback: Squid rewrites its process title (argv[0])
    name=""
    { IFS= read -r -d '' name < "${PROC_ROOT}/${pid}/cmdline"; } 2>/dev/null || true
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

# Soft limit "Max open files" of the process
read_soft_limit() {
    local f="${PROC_ROOT}/$1/limits" v
    [ -r "$f" ] || return 1
    v="$(awk '$1=="Max" && $2=="open" && $3=="files" {print $4; exit}' "$f" 2>/dev/null)"
    case "$v" in
        ''|*[!0-9]*) return 1 ;;
    esac
    printf '%s' "$v"
}

# Number of open file descriptors of a process
#   0 = ok, 1 = fd directory is gone, 2 = no read permission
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

# --- Options -----------------------------------------------------------------

# Translate long options into the short ones handled by getopts, so that
# "-w80" and "-w 80" keep working next to "--warning=80".
normalize_args() {
    NORMALIZED=()
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --config|--warning|--critical|--missing)
                if [ "$#" -lt 2 ]; then
                    printf 'UNKNOWN - option %s requires an argument\n' "$1" >&2
                    exit "$STATE_UNKNOWN"
                fi
                case "$1" in
                    --config)   NORMALIZED+=(-f "$2") ;;
                    --warning)  NORMALIZED+=(-w "$2") ;;
                    --critical) NORMALIZED+=(-c "$2") ;;
                    --missing)  NORMALIZED+=(-m "$2") ;;
                esac
                shift 2
                ;;
            --config=*)    NORMALIZED+=(-f "${1#*=}"); shift ;;
            --warning=*)   NORMALIZED+=(-w "${1#*=}"); shift ;;
            --critical=*)  NORMALIZED+=(-c "${1#*=}"); shift ;;
            --missing=*)   NORMALIZED+=(-m "${1#*=}"); shift ;;
            --help)            NORMALIZED+=(-h); shift ;;
            --version)         NORMALIZED+=(-V); shift ;;
            --)                NORMALIZED+=("$@"); break ;;
            *)                 NORMALIZED+=("$1"); shift ;;
        esac
    done
}

normalize_args "$@"
set -- "${NORMALIZED[@]}"

while getopts ":f:w:c:m:hV" opt; do
    case "$opt" in
        f) SQUID_CONF="$OPTARG" ;;
        w) WARN_PCT="$OPTARG" ;;
        c) CRIT_PCT="$OPTARG" ;;
        m) MISSING_STATE="$OPTARG" ;;
        h) usage; exit "$STATE_OK" ;;
        V) printf '%s %s\n' "$PROGNAME" "$VERSION"; exit "$STATE_OK" ;;
        \?) printf 'UNKNOWN - unknown option: -%s\n' "$OPTARG" >&2; usage >&2; exit "$STATE_UNKNOWN" ;;
        :)  printf 'UNKNOWN - option -%s requires an argument\n' "$OPTARG" >&2; usage >&2; exit "$STATE_UNKNOWN" ;;
    esac
done
shift $((OPTIND - 1))

if ! is_percent "$WARN_PCT" || ! is_percent "$CRIT_PCT"; then
    emit "$STATE_UNKNOWN" "thresholds have to be integers from 1 to 100 (w=${WARN_PCT} c=${CRIT_PCT})"
fi
if [ "$WARN_PCT" -ge "$CRIT_PCT" ]; then
    emit "$STATE_UNKNOWN" "warning threshold (${WARN_PCT}%) has to be lower than critical threshold (${CRIT_PCT}%)"
fi
WARN_PCT="$(normalize_percent "$WARN_PCT")"
CRIT_PCT="$(normalize_percent "$CRIT_PCT")"
MISSING_RC="$(state_from_name "$MISSING_STATE")" || {
    emit "$STATE_UNKNOWN" "invalid value for -m/--missing: ${MISSING_STATE} (allowed: unknown, warning, critical, ok)"
}

# --- Configured limit --------------------------------------------------------

conf_limit=""
if [ -r "$SQUID_CONF" ]; then
    conf_limit="$(read_conf_limit "$SQUID_CONF")" || conf_limit=""
fi
# "max_filedescriptors 0" means "use the OS limit" in Squid
case "$conf_limit" in
    ''|0) conf_limit="" ;;
esac

# --- Read Squid processes ----------------------------------------------------

pids=()
while IFS= read -r _line; do
    [ -n "$_line" ] && pids+=("$_line")
done < <(find_squid_pids)

if [ "${#pids[@]}" -eq 0 ]; then
    emit "$MISSING_RC" "Squid file descriptors: no running Squid process found (process name \"squid\") [squid.conf: ${SQUID_CONF}]"
fi

worst_used=-1
worst_pid=""
worst_soft=""
total=0
counted=0
denied=0
vanished=0

for pid in "${pids[@]}"; do
    used="$(count_fds "$pid")"
    rc=$?
    if [ "$rc" -eq 2 ]; then
        denied=$((denied + 1))
        continue
    fi
    if [ "$rc" -ne 0 ]; then
        # The process was gone between scan and evaluation - not an error.
        vanished=$((vanished + 1))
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
    if [ "$denied" -gt 0 ]; then
        emit "$STATE_UNKNOWN" "Squid file descriptors: no permission to read ${PROC_ROOT}/<pid>/fd (${#pids[@]} Squid process(es) found) - the check has to run as root"
    fi
    emit "$STATE_UNKNOWN" "Squid file descriptors: all ${vanished} Squid process(es) vanished while the check was running"
fi
[ "$worst_used" -lt 0 ] && worst_used=0

# --- Determine the effective limit -------------------------------------------
# 1. max_filedescriptors from squid.conf  (= 100 %, as required)
# 2. otherwise the soft limit of the process (Squid default if nothing is set)
# 3. otherwise the fallback

if [ -n "$conf_limit" ]; then
    limit="$conf_limit"
    limit_src="squid.conf: max_filedescriptors ${conf_limit}"
elif [ -n "$worst_soft" ]; then
    limit="$worst_soft"
    limit_src="OS soft limit (ulimit -n), directive not set"
else
    limit="$FALLBACK_LIMIT"
    limit_src="fallback (limit could not be determined)"
fi

mismatch=""
if [ -n "$conf_limit" ] && [ -n "$worst_soft" ] && [ "$worst_soft" -lt "$conf_limit" ]; then
    limit="$worst_soft"
    mismatch="squid.conf requests ${conf_limit}, but the process only runs with soft limit ${worst_soft} - effective limit ${worst_soft} used"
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

# --- Output ------------------------------------------------------------------

text="Squid file descriptors: ${worst_used}/${limit} used (${pct}%)"
case "$rc" in
    "$STATE_CRITICAL") text="${text} - critical threshold ${CRIT_PCT}% (${crit}) reached" ;;
    "$STATE_WARNING")  text="${text} - warning threshold ${WARN_PCT}% (${warn}) reached" ;;
    *)                 text="${text} - warning at ${warn} (${WARN_PCT}%), critical at ${crit} (${CRIT_PCT}%)" ;;
esac

notes="Limit: ${limit_src}"
[ -n "$worst_pid" ] && notes="${notes}, PID ${worst_pid}"
[ "${#pids[@]}" -gt 1 ] && notes="${notes}, ${#pids[@]} processes"
[ -n "$mismatch" ] && notes="${notes}; ${mismatch}"
[ "$denied" -gt 0 ] && notes="${notes}; ${denied} process(es) not readable"
[ "$vanished" -gt 0 ] && notes="${notes}; ${vanished} process(es) vanished"

perf="fds_used=${worst_used};${warn};${crit};0;${limit}"
perf="${perf} fds_pct=${pct};${WARN_PCT};${CRIT_PCT};0;100"
perf="${perf} fds_sum=${total}"
perf="${perf} procs=${#pids[@]}"

emit "$rc" "$text" "$notes" "$perf"
