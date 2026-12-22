# check_squid_filedescriptors

Custom Check für den **openITCOCKPIT Monitoring Agent** zur Überwachung der
Squid-Dateideskriptoren (File Descriptors).

| | |
|---|---|
| **Messwert** | Anzahl der aktuell belegten File Descriptors der Squid-Prozesse |
| **Quelle Belegung** | `/proc/<pid>/fd` (Anzahl der Einträge) |
| **Referenz = 100 %** | `max_filedescriptors <n>` aus `/etc/squid/squid.conf` |
| **WARNING** | ab 80 % → Exit 1 |
| **CRITICAL** | ab 90 % → Exit 2 |
| **UNKNOWN** | Exit 3 (z. B. kein Squid-Prozess, keine Leserechte) |

`OK` / `WARNING` / `CRITICAL` steht bewusst **nicht** im Ausgabetext – der
Zustand wird von openITCOCKPIT anhand des Return-Codes gesetzt.

## Dateien

| Datei | Zweck |
|---|---|
| `check_squid_filedescriptors.sh` | Der Check (Bash, keine Abhängigkeiten außer `awk`) |
| `customchecks.ini.snippet` | Fertige Sektion für den Agent |
| `test_check_squid_filedescriptors.sh` | Selbsttest mit synthetischem `/proc` (22 Fälle) |

## Installation

**1. Script nach `/usr/local/bin` kopieren und ausführbar machen**

```bash
install -o root -g root -m 0755 check_squid_filedescriptors.sh \
        /usr/local/bin/check_squid_filedescriptors.sh
```

**2. Check beim Agent registrieren**

Sektion aus `customchecks.ini.snippet` in `/etc/openitcockpit-agent/customchecks.ini`
einfügen (Pfad ist in `/etc/openitcockpit-agent/config.ini` über
`customchecks = ...` hinterlegt):

```ini
[check_squid_filedescriptors]
  command = /usr/local/bin/check_squid_filedescriptors.sh
  interval = 60
  timeout = 10
  enabled = true
```

**3. Agent neu starten**

```bash
systemctl restart openitcockpit-agent
```

**4. Service im Webinterface anlegen**

`openITCOCKPIT Agent → Agents Overview → Pull / Push → Edit` und beim Schritt
*Create services* den Check `check_squid_filedescriptors` auswählen.

## Manuell testen

```bash
sudo /usr/local/bin/check_squid_filedescriptors.sh; echo "rc=$?"
```

Beispielausgaben:

```
# OK
Squid Filedeskriptoren: 231/4096 belegt (5.6%) - Warnung ab 3277 (80%), Critical ab 3687 (90%) [Limit: squid.conf: max_filedescriptors 4096, PID 4711] | fds_used=231;3277;3687;0;4096 fds_pct=5.6;80;90;0;100 fds_sum=231 procs=1

# WARNING (rc=1)
Squid Filedeskriptoren: 3300/4096 belegt (80.5%) - Warnschwelle 80% (3277) erreicht [Limit: squid.conf: max_filedescriptors 4096, PID 4711] | ...

# CRITICAL (rc=2)
Squid Filedeskriptoren: 3700/4096 belegt (90.3%) - kritische Schwelle 90% (3687) erreicht [Limit: squid.conf: max_filedescriptors 4096, PID 4711] | ...
```

Die Schwellen werden aufgerundet: Bei 4096 sind 80 % = 3277 und 90 % = 3687,
d. h. der erste Wert, der die Prozentmarke tatsächlich erreicht, löst aus.

## Perfdata

| Datenquelle | Bedeutung |
|---|---|
| `fds_used` | belegte Deskriptoren des **am stärksten belegten** Squid-Prozesses (mit Warn-/Crit-/Min-/Max-Grenzen) |
| `fds_pct` | Auslastung in Prozent |
| `fds_sum` | Summe über **alle** Squid-Prozesse (nur informativ) |
| `procs` | Anzahl gefundener Squid-Prozesse |

## Wie das Limit bestimmt wird

Das Limit gilt bei Squid **pro Prozess**. Bei `workers N` hat also jeder Worker
sein eigenes Kontingent – deshalb bewertet der Check den vollsten Prozess, nicht
die Summe.

| Priorität | Quelle | Bedingung |
|---|---|---|
| 1 | `max_filedescriptors <n>` aus der squid.conf | Direktive aktiv gesetzt und > 0 |
| 2 | Soft-Limit des Prozesses (`ulimit -n`, aus `/proc/<pid>/limits`) | Direktive nicht gesetzt, `0` oder ab Squid 8 |
| 3 | 1024 | Limit nicht ermittelbar |

Die Fallback-Kette entspricht dem dokumentierten Squid-Verhalten: Laut
[squid-cache.org](https://www.squid-cache.org/Doc/config/max_filedescriptors/)
ist der Default *„Use operating system soft limit set by ulimit"*, und
`max_filedescriptors` ist der Nachfolger der alten Direktive `max_filedesc`
(beide Namen werden erkannt, der letzte Eintrag gewinnt – wie bei Squid selbst).
Ab Squid 8 ist die Direktive entfernt, dort greift automatisch Priorität 2.

**Sonderfall:** Ist in der squid.conf ein höherer Wert eingetragen, als der
Prozess tatsächlich als Soft-Limit hat (z. B. `4096` in der Config, aber nur
`1024` im Prozess, weil das Hard-Limit nicht angehoben wurde), dann rechnet der
Check mit dem **wirksamen** Limit 1024 und weist im Text darauf hin:

```
... [Limit: squid.conf: max_filedescriptors 4096, PID 4711; squid.conf fordert 4096,
der Prozess laeuft aber nur mit Soft-Limit 1024 - wirksames Limit 1024 verwendet]
```

Das ist beabsichtigt: Eine Warnung bei 80 % eines Limits, das der Prozess nie
erreichen kann, wäre wertlos.

## Optionen

```
-f PFAD   Pfad zur squid.conf              (Standard: /etc/squid/squid.conf)
-w PROZ   Warning-Schwelle in Prozent      (Standard: 80)
-c PROZ   Critical-Schwelle in Prozent     (Standard: 90)
-m ZUST   Zustand ohne Squid-Prozess: unknown | warning | critical | ok
                                           (Standard: unknown)
-h        Hilfe
-V        Version
```

Zusätzlich per Umgebungsvariable: `SQUID_CONF`, `WARN_PCT`, `CRIT_PCT`,
`MISSING_STATE`. (`PROC_ROOT` und `FALLBACK_LIMIT` existieren nur für den
Selbsttest.)

## Wichtige Hinweise

- **Der Check muss als root laufen**, sonst ist `/proc/<pid>/fd` nicht lesbar.
  Der Agent-Dienst läuft standardmäßig als root; dann ist nichts zu tun.
  Läuft er als unprivilegierter Nutzer, liefert der Check `UNKNOWN` mit
  entsprechendem Hinweis.
- **Kein laufender Squid-Prozess** ergibt per Default `UNKNOWN` (Exit 3), damit
  ein Squid-Neustart keine falschen Alarme auslöst. Mit `-m critical` kann
  stattdessen `CRITICAL` erzwungen werden – sinnvoll nur, wenn es keinen
  separaten Prozess-Check gibt.
- **`include`-Direktiven** in der squid.conf werden nicht ausgewertet. Steht
  `max_filedescriptors` in einer eingebundenen Datei, greift Priorität 2
  (Soft-Limit). Bei Bedarf den Pfad mit `-f` direkt auf die Datei zeigen lassen.
- **Container:** Läuft Squid in einem eigenen PID-Namespace (Docker/LXC), sieht
  der Agent auf dem Host den Prozess nicht und meldet `UNKNOWN`. Der Check
  gehört dann in den Container.
- **Squid prüft sich selbst** u. a. über `squidclient mgr:info` (Zeile
  „File descriptor usage for squid"). Das ist eine gute Gegenprobe, benötigt
  aber `squidclient` und einen aktivierten Cache-Manager.

## Selbsttest

Ohne Squid und ohne root ausführbar – baut einen synthetischen `/proc`-Baum:

```bash
./test_check_squid_filedescriptors.sh
```

Geprüft werden u. a.: exakte Schwellenwerte (79,9 % / 80,0 % / 89,9 % / 90,0 %),
Kommentarzeilen wie `#TAG: max_filedescriptors`, die alte Direktive
`max_filedesc`, `max_filedescriptors 0`, „letzte Direktive gewinnt",
Worker-Prozessnamen wie `(squid-1)`, das Ignorieren von `squidclient` /
`squidGuard`, Mehrprozess-Betrieb, fehlende Leserechte sowie die
Kommandozeilenoptionen.
