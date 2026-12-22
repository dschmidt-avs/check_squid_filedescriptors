# check_squid_filedescriptors

Bash custom check for the openITCOCKPIT monitoring agent. It compares the file
descriptors currently held by the Squid processes with `max_filedescriptors`
from `squid.conf` and reports the usage as a percentage.

## Requirements

- Squid runs on the same host as the monitoring agent
- `bash` 4.4 or newer, `awk`
- Read access to `/proc/<pid>/fd` – the check has to run as root (the agent
  service does by default)

## What is checked

| | |
|---|---|
| **Value** | File descriptors currently held by the Squid processes |
| **Source of the usage** | Number of entries in `/proc/<pid>/fd` |
| **Reference = 100 %** | `max_filedescriptors <n>` from `/etc/squid/squid.conf` |
| **WARNING** | from 80 % → exit 1 |
| **CRITICAL** | from 90 % → exit 2 |
| **UNKNOWN** | exit 3 (e.g. no Squid process, no read permission) |

The words `OK` / `WARNING` / `CRITICAL` are deliberately not part of the output
text – openITCOCKPIT sets the state from the return code.

## The effective limit

The limit applies per process in Squid. With `workers N` every worker has its
own budget, so the check evaluates the busiest process, not the sum.

| Priority | Source | Condition |
|---|---|---|
| 1 | `max_filedescriptors <n>` from squid.conf | directive set and > 0 |
| 2 | Soft limit of the process (`ulimit -n`, from `/proc/<pid>/limits`) | directive not set, `0`, or Squid 8 |
| 3 | 1024 | limit cannot be determined |

The fallback chain follows the documented Squid behaviour: according to
[squid-cache.org](https://www.squid-cache.org/Doc/config/max_filedescriptors/)
the default is *"Use operating system soft limit set by ulimit"*.
`max_filedescriptors` is the successor of the old directive `max_filedesc`
(both names are recognised, the last entry wins – like in Squid itself). Squid 8
removed the directive, there priority 2 applies automatically.

Thresholds are rounded up: with 4096, 80 % is 3277 and 90 % is 3687, so the
first value that actually reaches the mark triggers.

**Special case:** if squid.conf requests more than the process can hold (for
example `4096` in the config but only `1024` as soft limit, because the hard
limit was never raised), the check uses the *effective* limit 1024 and says so
in the output:

```
... [Limit: squid.conf: max_filedescriptors 4096, PID 4711; squid.conf requests 4096, but the process only runs with soft limit 1024 - effective limit 1024 used]
```

That is intentional: a warning at 80 % of a limit the process can never reach
would be useless.

## Arguments

| Argument | Description | Default |
|---|---|---|
| `-f`, `--config PATH` | Path to squid.conf | `/etc/squid/squid.conf` |
| `-w`, `--warning PCT` | Warning threshold in percent | `80` |
| `-c`, `--critical PCT` | Critical threshold in percent | `90` |
| `-m`, `--missing STATE` | State if no Squid process runs: `unknown`, `warning`, `critical`, `ok` | `unknown` |
| `-h`, `--help` | Show help | – |
| `-V`, `--version` | Show version | – |

Long options can also be written as `--option=value`.
Environment variables: `SQUID_CONF`, `WARN_PCT`, `CRIT_PCT`, `MISSING_STATE`.
`PROC_ROOT` and `FALLBACK_LIMIT` exist for the self test only.

## Examples

```bash
sudo /usr/local/bin/check_squid_filedescriptors.sh; echo "rc=$?"
```

```
# OK
Squid file descriptors: 231/4096 used (5.6%) - warning at 3277 (80%), critical at 3687 (90%) [Limit: squid.conf: max_filedescriptors 4096, PID 4711] | fds_used=231;3277;3687;0;4096 fds_pct=5.6;80;90;0;100 fds_sum=231 procs=1

# WARNING (rc=1)
Squid file descriptors: 3300/4096 used (80.5%) - warning threshold 80% (3277) reached [Limit: squid.conf: max_filedescriptors 4096, PID 4711] | ...

# CRITICAL (rc=2)
Squid file descriptors: 3700/4096 used (90.3%) - critical threshold 90% (3687) reached [Limit: squid.conf: max_filedescriptors 4096, PID 4711] | ...
```

Other squid.conf, custom thresholds, CRITICAL instead of UNKNOWN when Squid is
not running:

```bash
./check_squid_filedescriptors.sh -f /etc/squid/other/squid.conf -w 75 -c 85 -m critical
```

## Installation

**1. Copy the script to `/usr/local/bin` and make it executable**

```bash
install -o root -g root -m 0755 check_squid_filedescriptors.sh \
        /usr/local/bin/check_squid_filedescriptors.sh
```

**2. Register the check in the agent**

Add the section from `customchecks.ini.snippet` to
`/etc/openitcockpit-agent/customchecks.ini` (the path is configured in
`/etc/openitcockpit-agent/config.ini` via `customchecks = ...`):

```ini
[check_squid_filedescriptors]
  command = /usr/local/bin/check_squid_filedescriptors.sh
  interval = 60
  timeout = 10
  enabled = true
```

**3. Restart the agent**

```bash
systemctl restart openitcockpit-agent
```

**4. Create the service in the web interface**

`openITCOCKPIT Agent → Agents Overview → Pull / Push → Edit` and select the
check `check_squid_filedescriptors` in the *Create services* step.

## Perfdata

| Label | Meaning |
|---|---|
| `fds_used` | descriptors of the **busiest** Squid process (with warning/critical/min/max bounds) |
| `fds_pct` | usage in percent |
| `fds_sum` | sum over **all** Squid processes (informational only) |
| `procs` | number of Squid processes found |

## Notes

- **No running Squid process** results in `UNKNOWN` by default, so a Squid
  restart does not raise a false alarm. Use `-m critical` to force `CRITICAL`
  instead – only useful if there is no separate process check.
- **`include` directives** in squid.conf are evaluated the way Squid does it: a
  list of files, wildcards, and nesting up to 16 levels. Relative paths are
  resolved against the including file. The last directive in the resulting
  order wins.
- **Containers:** if Squid runs in its own PID namespace (Docker/LXC), the agent
  does not see the process on the host and reports `UNKNOWN`. The check belongs
  inside the container then.
- **Squid checks itself** via `squidclient mgr:info` (line "File descriptor
  usage for squid"). That is a good cross-check, but needs `squidclient` and an
  enabled cache manager.

## Development

```bash
./test_check_squid_filedescriptors.sh   # 35 cases, synthetic /proc, no root needed
shellcheck check_squid_filedescriptors.sh test_check_squid_filedescriptors.sh
```

Both run in CI on every push.
