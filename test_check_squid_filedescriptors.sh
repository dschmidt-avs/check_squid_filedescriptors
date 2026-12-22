#!/bin/bash
# =============================================================================
#  Self test for check_squid_filedescriptors.sh
#
#  Copyright (C) 2015-2025  it-novum GmbH
#  Copyright (C) 2025-today AVENDIS GmbH
#
#  This file is licensed under the terms of the openITCOCKPIT Enterprise
#  Edition license agreement. The license agreement and license key were
#  sent with the order confirmation.
#
#  Builds a synthetic /proc tree and a synthetic squid.conf and checks all
#  threshold and edge cases. No real Squid is required.
#
#  Usage: ./test_check_squid_filedescriptors.sh
#  Exit : 0 = all tests passed, 1 = at least one test failed
# =============================================================================

set -u

SCRIPT="$(cd "$(dirname "$0")" && pwd)/check_squid_filedescriptors.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass=0
fail=0

# --- Test environment --------------------------------------------------------

# make_proc <pid> <comm> <fd count> <soft limit>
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

# make_conf <lines...>
make_conf() {
    printf '%s\n' "$@" > "$TMP/squid.conf"
}

reset_env() {
    rm -rf "$TMP/proc" "$TMP/squid.conf" "$TMP/conf.d"
    mkdir -p "$TMP/proc"
}

# run_plugin [arguments...] - prints combined output, returns plugin rc
run_plugin() {
    PROC_ROOT="$TMP/proc" SQUID_CONF="$TMP/squid.conf" "$SCRIPT" "$@" 2>&1
}

# check_case <description> <expected rc> <expected text> [arguments...]
check_case() {
    local desc="$1" want_rc="$2" want_text="$3"
    shift 3
    local out rc
    out="$(run_plugin "$@")"
    rc=$?
    if [ "$rc" -ne "$want_rc" ]; then
        printf 'FAIL  %s\n      expected rc=%s, got rc=%s\n      %s\n' \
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
            printf 'FAIL  %s\n      text "%s" missing in:\n      %s\n' "$desc" "$want_text" "$out"
            fail=$((fail + 1))
            ;;
    esac
}

# check_no_noise <description> [arguments...] - output must not contain stderr
# noise of a vanished process
check_no_noise() {
    local desc="$1"
    shift
    local out
    out="$(run_plugin "$@")"
    case "$out" in
        *"No such file"*)
            printf 'FAIL  %s\n      stderr noise in output:\n      %s\n' "$desc" "$out"
            fail=$((fail + 1))
            ;;
        *)
            printf 'PASS  %s\n      %s\n' "$desc" "$out"
            pass=$((pass + 1))
            ;;
    esac
}

echo "=== Thresholds (limit 1000 from squid.conf) ==="

# 100/1000 = 10 % -> OK
reset_env
make_proc 4711 squid 100 4096
make_conf "#TAG: max_filedescriptors" "#	max_filedescriptors 1024" "max_filedescriptors 1000"
check_case "10 % -> OK (comment lines ignored)" 0 "100/1000 used (10.0%)"

# 799/1000 = 79.9 % -> OK (exactly below the threshold)
reset_env
make_proc 4711 squid 799 4096
make_conf "max_filedescriptors 1000"
check_case "79.9 % -> OK" 0 "799/1000 used (79.9%)"

# 800/1000 = 80.0 % -> WARNING
reset_env
make_proc 4711 squid 800 4096
make_conf "max_filedescriptors 1000"
check_case "80.0 % -> WARNING" 1 "warning threshold 80% (800) reached"

# 899/1000 = 89.9 % -> WARNING
reset_env
make_proc 4711 squid 899 4096
make_conf "max_filedescriptors 1000"
check_case "89.9 % -> WARNING" 1 "899/1000 used (89.9%)"

# 900/1000 = 90.0 % -> CRITICAL
reset_env
make_proc 4711 squid 900 4096
make_conf "max_filedescriptors 1000"
check_case "90.0 % -> CRITICAL" 2 "critical threshold 90% (900) reached"

# 1000/1000 = 100 % -> CRITICAL
reset_env
make_proc 4711 squid 1000 4096
make_conf "max_filedescriptors 1000"
check_case "100 % -> CRITICAL" 2 "1000/1000 used (100.0%)"

echo
echo "=== Configuration parsing ==="

# the last directive wins (like in Squid)
reset_env
make_proc 4711 squid 100 4096
make_conf "max_filedescriptors 512" "max_filedescriptors 1000"
check_case "last directive wins" 0 "/1000 used"

# the old directive max_filedesc is accepted as well
reset_env
make_proc 4711 squid 100 4096
make_conf "max_filedesc 1000"
check_case "old directive max_filedesc" 0 "/1000 used"

# a commented out directive must not apply -> fall back to the soft limit
reset_env
make_proc 4711 squid 850 1000
make_conf "# max_filedescriptors 5000" "#TAG: max_filedescriptors"
check_case "commented out -> OS soft limit" 1 "OS soft limit (ulimit -n)"

# a directive of 0 means "use the OS limit" in Squid
reset_env
make_proc 4711 squid 850 1000
make_conf "max_filedescriptors 0"
check_case "directive 0 -> OS soft limit" 1 "OS soft limit (ulimit -n)"

# the configured limit cannot be held by the process
reset_env
make_proc 4711 squid 850 1024
make_conf "max_filedescriptors 4096"
check_case "conf 4096 / rlimit 1024 -> effective limit" 1 "effective limit 1024 used"

echo
echo "=== Process detection ==="

# several processes: the busiest one wins
reset_env
make_proc 100 squid 10 4096
make_proc 200 squid 850 4096
make_proc 300 squid 20 4096
make_conf "max_filedescriptors 1000"
check_case "busiest worker wins" 1 "PID 200"

# worker with process title "(squid-1)" and unrelated processes
reset_env
make_proc 100 squid 5 4096
make_proc 200 "(squid-1)" 800 4096
make_proc 300 squidclient 5000 4096
make_proc 400 squidGuard 5000 4096
make_conf "max_filedescriptors 1000"
check_case "worker title detected, squidclient/squidGuard ignored" 1 "800/1000"

# no Squid process -> UNKNOWN
reset_env
make_conf "max_filedescriptors 1000"
check_case "no Squid process -> UNKNOWN" 3 "no running Squid process found"

# no Squid process, configurable to CRITICAL
reset_env
make_conf "max_filedescriptors 1000"
check_case "-m critical without process -> CRITICAL" 2 "no running Squid process found" -m critical

echo
echo "=== Options and edge cases ==="

# custom thresholds: 550/1000 is between 50 % and 60 %
reset_env
make_proc 4711 squid 550 4096
make_conf "max_filedescriptors 1000"
check_case "custom thresholds -w 50 -c 60 -> WARNING" 1 "warning threshold 50% (500) reached" -w 50 -c 60

# custom thresholds: 600/1000 hits the 60 % threshold exactly
reset_env
make_proc 4711 squid 600 4096
make_conf "max_filedescriptors 1000"
check_case "custom thresholds -w 50 -c 60 -> CRITICAL at 60%" 2 "critical threshold 60% (600) reached" -w 50 -c 60

# invalid thresholds
reset_env
make_proc 4711 squid 10 4096
make_conf "max_filedescriptors 1000"
check_case "w >= c -> UNKNOWN" 3 "has to be lower" -w 90 -c 80
check_case "w = 0 -> UNKNOWN" 3 "integers from 1 to 100" -w 0 -c 90

# leading zeros must not be read as octal numbers (regression)
reset_env
make_proc 4711 squid 850 4096
make_conf "max_filedescriptors 1000"
check_case "leading zeros -w 080 -c 090 -> WARNING" 1 "warning threshold 80% (800) reached" -w 080 -c 090
check_case "leading zeros keep the perfdata intact" 1 "fds_used=850;800;900;0;1000" -w 080 -c 090

# missing squid.conf -> fall back to the process soft limit
reset_env
make_proc 4711 squid 850 1000
check_case "squid.conf missing -> soft limit" 1 "OS soft limit (ulimit -n)"

# perfdata is written
reset_env
make_proc 4711 squid 100 4096
make_conf "max_filedescriptors 1000"
check_case "perfdata is written" 0 "| fds_used=100;800;900;0;1000"

echo
echo "=== Long options ==="

reset_env
make_proc 4711 squid 550 4096
make_conf "max_filedescriptors 1000"
check_case "--warning/--critical with a space" 1 "warning threshold 50% (500) reached" --warning 50 --critical 60
check_case "--warning=50 --critical=60" 1 "warning threshold 50% (500) reached" --warning=50 --critical=60
check_case "--config" 0 "/1000 used" --config "$TMP/squid.conf"

reset_env
make_conf "max_filedescriptors 1000"
check_case "--missing critical" 2 "no running Squid process found" --missing critical

echo
echo "=== include directives ==="

# directive from an included file
reset_env
mkdir -p "$TMP/conf.d"
printf 'max_filedescriptors 1000\n' > "$TMP/conf.d/10-fd.conf"
make_proc 4711 squid 100 4096
make_conf "include $TMP/conf.d/*.conf"
check_case "directive from an included file" 0 "/1000 used"

# a later directive in the main file wins over the include
make_conf "include $TMP/conf.d/*.conf" "max_filedescriptors 2000"
check_case "directive after the include wins" 0 "/2000 used"

# nested include, relative to the including file
mkdir -p "$TMP/conf.d/nested"
printf 'include nested/20-fd.conf\n' > "$TMP/conf.d/10-fd.conf"
printf 'max_filedescriptors 3000\n' > "$TMP/conf.d/nested/20-fd.conf"
make_conf "include $TMP/conf.d/10-fd.conf"
check_case "nested include resolved relative to the including file" 0 "/3000 used"

# several files on one include line: the last one wins
make_proc 4711 squid 100 6000
printf 'max_filedescriptors 4000\n' > "$TMP/conf.d/10-fd.conf"
printf 'max_filedescriptors 5000\n' > "$TMP/conf.d/30-fd.conf"
make_conf "include $TMP/conf.d/10-fd.conf $TMP/conf.d/30-fd.conf"
check_case "list of includes, last one wins" 0 "/5000 used"

# a commented out include is ignored -> soft limit
make_proc 4711 squid 850 1000
make_conf "# include $TMP/conf.d/30-fd.conf"
check_case "commented include ignored -> soft limit" 1 "OS soft limit (ulimit -n)"

echo
echo "=== Vanished processes ==="

# process is still in /proc but its fd directory is already gone
reset_env
mkdir -p "$TMP/proc/4711"
printf 'squid\n' > "$TMP/proc/4711/comm"
make_conf "max_filedescriptors 1000"
check_case "fd directory gone -> vanished, not a permission problem" 3 "vanished while the check was running"

# comm and cmdline are gone: no stderr noise, process is simply not Squid
reset_env
mkdir -p "$TMP/proc/4711"
make_conf "max_filedescriptors 1000"
check_no_noise "missing comm/cmdline does not print stderr noise"

# no read permission on /proc/<pid>/fd (cannot be simulated as root)
if [ "$(id -u)" -ne 0 ]; then
    echo
    echo "=== Permission handling ==="
    reset_env
    make_proc 4711 squid 10 4096
    make_conf "max_filedescriptors 1000"
    chmod 000 "$TMP/proc/4711/fd"
    check_case "fd directory not readable -> UNKNOWN" 3 "no permission"
    chmod 755 "$TMP/proc/4711/fd"
fi

echo
echo "==============================================="
printf 'Passed: %d   Failed: %d\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
exit 0
