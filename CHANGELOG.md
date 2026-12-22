# Changelog

## 1.1.0

### Fixed

- Thresholds with leading zeros (`-w 080`) were read as octal numbers by bash:
  the warning threshold silently dropped out and the perfdata stayed empty.
- A Squid process that disappeared between the PID scan and the evaluation
  printed `No such file or directory` to stderr, which ended up in the plugin
  output of the agent.
- A vanished `/proc/<pid>/fd` directory was counted as "no read permission",
  which produced a misleading "the check has to run as root" message. Vanished
  processes and missing permissions are now reported separately.

### Changed

- Script, output, help text, README and the agent snippet are in English.
- Copyright header and openITCOCKPIT Enterprise Edition license note added.
- CI workflow with shellcheck and the self test added.
- Self test extended to 26 cases, including regressions for the three fixes.

## 1.0.0

- Initial version: monitors the file descriptors of the Squid processes against
  `max_filedescriptors` from `squid.conf`.
