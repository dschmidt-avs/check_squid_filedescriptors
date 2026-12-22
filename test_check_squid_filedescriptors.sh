#!/bin/bash
# =============================================================================
#  Selbsttest fuer check_squid_filedescriptors.sh
#
#  Baut einen synthetischen /proc-Baum und eine synthetische squid.conf auf und
#  prueft alle Schwellen- und Sonderfaelle. Es wird KEIN echtes Squid benoetigt.
#
#  Aufruf: ./test_check_squid_filedescriptors.sh
#  Exit  : 0 = alle Tests bestanden, 1 = mindestens ein Test fehlgeschlagen
# =============================================================================

set -u

SCRIPT="$(cd "$(dirname "$0")" && pwd)/check_squid_filedescriptors.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0

# --- Testumgebung ------------------------------------------------------------

# make_proc <pid> <comm> <anzahl_fds> <soft_limit>
make_proc() {
    local pid="$1" comm="$2" nfds="$3" soft="$4" d i
    d="$TMP/proc/$pid"
    mkdir -p "$d/fd"
    printf '%s\n' "$comm" > "$d/comm"
    : > "$d/cmdline"
    for ((i = 1; i <= nfds; i++)); do
        : > "$d/fd/$i"
    done
    cat > "$d/limits" <<EOF
Limit                     Soft Limit           Hard Limit           Units
Max cpu time              unlimited            unlimited            seconds
Max open files            ${soft}              $((soft * 4))        files
Max locked memory         65536                65536                bytes
EOF
}

# make_conf <zeilen...>
make_conf() {
    printf '%s\n' "$@" > "$TMP/squid.conf"
}

reset_env() {
    rm -rf "$TMP/proc" "$TMP/squid.conf"
    mkdir -p "$TMP/proc"
}

# check_case <beschreibung> <erwarteter_rc> <erwarteter_text> [argumente...]
check_case() {
    local desc="$1" want_rc="$2" want_text="$3"
    shift 3
    local out rc
    out="$(PROC_ROOT="$TMP/proc" SQUID_CONF="$TMP/squid.conf" "$SCRIPT" "$@" 2>&1)"
    rc=$?
    if [ "$rc" -ne "$want_rc" ]; then
        printf 'FAIL  %s\n      erwartet rc=%s, bekommen rc=%s\n      %s\n' \
            "$desc" "$want_rc" "$rc" "$out"
        fail=$((fail + 1))
        return
    fi
    case "$out" in
        *"$want_text"*)
            printf 'PASS  %s\n      rc=%s  %s\n' "$desc" "$rc" "$out"
            pass=$((pass + 1))
            ;;
        *)
            printf 'FAIL  %s\n      Text "%s" fehlt in:\n      %s\n' "$desc" "$want_text" "$out"
            fail=$((fail + 1))
            ;;
    esac
}

echo "=== Schwellenwerte (Limit 1000 aus squid.conf) ==="

# 100/1000 = 10 % -> OK
reset_env
make_proc 4711 squid 100 4096
make_conf "#TAG: max_filedescriptors" "#	max_filedescriptors 1024" "max_filedescriptors 1000"
check_case "10 % -> OK (Kommentarzeilen ignoriert)" 0 "100/1000 belegt (10.0%)"

# 799/1000 = 79,9 % -> OK (Grenze exakt unter 80 %)
reset_env
make_proc 4711 squid 799 4096
make_conf "max_filedescriptors 1000"
check_case "79,9 % -> OK" 0 "799/1000 belegt (79.9%)"

# 800/1000 = 80,0 % -> WARNING
reset_env
make_proc 4711 squid 800 4096
make_conf "max_filedescriptors 1000"
check_case "80,0 % -> WARNING" 1 "Warnschwelle 80% (800) erreicht"

# 899/1000 = 89,9 % -> WARNING
reset_env
make_proc 4711 squid 899 4096
make_conf "max_filedescriptors 1000"
check_case "89,9 % -> WARNING" 1 "899/1000 belegt (89.9%)"

# 900/1000 = 90,0 % -> CRITICAL
reset_env
make_proc 4711 squid 900 4096
make_conf "max_filedescriptors 1000"
check_case "90,0 % -> CRITICAL" 2 "kritische Schwelle 90% (900) erreicht"

# 1000/1000 = 100 % -> CRITICAL
reset_env
make_proc 4711 squid 1000 4096
make_conf "max_filedescriptors 1000"
check_case "100 % -> CRITICAL" 2 "1000/1000 belegt (100.0%)"

echo
echo "=== Konfigurations-Parsing ==="

# letzte Direktive gewinnt (wie bei Squid)
reset_env
make_proc 4711 squid 100 4096
make_conf "max_filedescriptors 512" "max_filedescriptors 1000"
check_case "letzte Direktive gewinnt" 0 "/1000 belegt"

# alte Direktive max_filedesc wird ebenfalls akzeptiert
reset_env
make_proc 4711 squid 100 4096
make_conf "max_filedesc 1000"
check_case "alte Direktive max_filedesc" 0 "/1000 belegt"

# auskommentierte Direktive darf nicht greifen -> Fallback Soft-Limit
reset_env
make_proc 4711 squid 850 1000
make_conf "# max_filedescriptors 5000" "#TAG: max_filedescriptors"
check_case "auskommentiert -> OS-Soft-Limit" 1 "OS-Soft-Limit (ulimit -n)"

# Direktive = 0 bedeutet bei Squid "OS-Limit verwenden"
reset_env
make_proc 4711 squid 850 1000
make_conf "max_filedescriptors 0"
check_case "Direktive 0 -> OS-Soft-Limit" 1 "OS-Soft-Limit (ulimit -n)"

# Konfiguriertes Limit kann vom Prozess nicht gehalten werden
reset_env
make_proc 4711 squid 850 1024
make_conf "max_filedescriptors 4096"
check_case "conf 4096 / rlimit 1024 -> wirksames Limit" 1 "wirksames Limit 1024 verwendet"

echo
echo "=== Prozess-Erkennung ==="

# mehrere Prozesse: der vollste gewinnt
reset_env
make_proc 100 squid 10 4096
make_proc 200 squid 850 4096
make_proc 300 squid 20 4096
make_conf "max_filedescriptors 1000"
check_case "vollster Worker gewinnt" 1 "PID 200"

# Worker mit Prozess-Titel "(squid-1)" und Fremdprozesse
reset_env
make_proc 100 squid 5 4096
make_proc 200 "(squid-1)" 800 4096
make_proc 300 squidclient 5000 4096
make_proc 400 squidGuard 5000 4096
make_conf "max_filedescriptors 1000"
check_case "Worker-Titel erkannt, squidclient/squidGuard ignoriert" 1 "800/1000"

# kein Squid-Prozess -> UNKNOWN
reset_env
make_conf "max_filedescriptors 1000"
check_case "kein Squid-Prozess -> UNKNOWN" 3 "kein laufender Squid-Prozess gefunden"

# kein Squid-Prozess, konfigurierbar auf CRITICAL
reset_env
make_conf "max_filedescriptors 1000"
check_case "-m critical ohne Prozess -> CRITICAL" 2 "kein laufender Squid-Prozess gefunden" -m critical

echo
echo "=== Optionen und Sonderfaelle ==="

# eigene Schwellen: 550/1000 liegt zwischen 50 % und 60 %
reset_env
make_proc 4711 squid 550 4096
make_conf "max_filedescriptors 1000"
check_case "eigene Schwellen -w 50 -c 60 -> WARNING" 1 "Warnschwelle 50% (500) erreicht" -w 50 -c 60

# eigene Schwellen: 600/1000 erreicht die 60 %-Schwelle exakt
reset_env
make_proc 4711 squid 600 4096
make_conf "max_filedescriptors 1000"
check_case "eigene Schwellen -w 50 -c 60 -> CRITICAL bei 60%" 2 "kritische Schwelle 60% (600) erreicht" -w 50 -c 60

# ungueltige Schwellen
reset_env
make_proc 4711 squid 10 4096
make_conf "max_filedescriptors 1000"
check_case "w >= c -> UNKNOWN" 3 "muss kleiner" -w 90 -c 80
check_case "w = 0 -> UNKNOWN" 3 "ganze Zahlen von 1 bis 100" -w 0 -c 90

# fehlende squid.conf -> Fallback auf Prozess-Soft-Limit
reset_env
make_proc 4711 squid 850 1000
check_case "squid.conf fehlt -> Soft-Limit" 1 "OS-Soft-Limit (ulimit -n)"

# Perfdata vorhanden
reset_env
make_proc 4711 squid 100 4096
make_conf "max_filedescriptors 1000"
check_case "Perfdata wird ausgegeben" 0 "| fds_used=100;800;900;0;1000"

# keine Leserechte auf /proc/<pid>/fd (als root nicht simulierbar)
if [ "$(id -u)" -ne 0 ]; then
    echo
    echo "=== Rechteentzug ==="
    reset_env
    make_proc 4711 squid 10 4096
    make_conf "max_filedescriptors 1000"
    chmod 000 "$TMP/proc/4711/fd"
    check_case "fd-Verzeichnis nicht lesbar -> UNKNOWN" 3 "keine Leserechte"
    chmod 755 "$TMP/proc/4711/fd"
fi

echo
echo "==============================================="
printf 'Bestanden: %d   Fehlgeschlagen: %d\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
exit 0
