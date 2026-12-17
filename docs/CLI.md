# phpup CLI contract (v1)

Machine-readable status and non-interactive control, so a GUI, tray app, or CI job can
drive phpup without the interactive dashboard.

Non-goal: a daemon, a socket API, or a rewrite of the install/update engine.

**Status:** implemented — `phpup.ps1` 2.5.6 on Windows and `phpup.sh` 1.4.0 on macOS/Linux.
The `switch` verb (section 13) is released on both platforms as of 2.5.6 and 1.3.5, including
`--add` for registering a root without handing the ports over. The Windows desktop panel in
[`panel/`](../panel/README.md) consumes this
contract; it is the reason the contract exists.

---

## 1. Invocation

Windows:

```
powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File C:\phpup\phpup.ps1 status -Json
```

macOS / Linux:

```
/bin/bash ~/phpup/phpup.sh status --json
```

`-NoProfile` is not optional for the GUI: a profile costs 200-400ms and the panel polls.

No arguments = today's interactive dashboard, byte-for-byte unchanged.

---

## 2. Verbs (v1)

| Verb      | Side effects | Notes                                              |
|-----------|--------------|----------------------------------------------------|
| `status`  | none         | read-only probe, never writes, never prompts       |
| `start`   | starts       | idempotent                                         |
| `stop`    | stops        | idempotent                                         |
| `restart` | stop + start | idempotent                                         |
| `service` | starts or stops one service | `phpup.sh` only, pacman backend; `service start\|stop apache\|php\|mariadb`; see §17 |
| `dashboard` | opens the interactive terminal dashboard | `phpup.sh` only, optional action; see §18 |
| `apps`    | none         | `phpup.sh` only; lists projects under the website root; see §16 |
| `switch`  | stops one stack, starts another | hands ports 80/3306 over; see §13    |
| `backup`  | writes a dump file | one portable SQL file; see §14                     |
| `website-root` | reads or updates Apache configuration | macOS/Linux only, requires elevation to update |
| `version` | none         | prints script version, no config or stack access   |
| `help`    | none         | usage text, exit 0                                 |

Reserved for v2, do not alias these names: `install`, `update`, `delete`, `doctor`.

`phpup.sh` also carries the macOS/Linux-only helpers the Omarchy bar menu drives: `apps` (§16),
`service` (§17) and `dashboard` (§18). `phpup.ps1` does not implement them.

### Website root

`phpup website-root` prints the configured path. Add `--path <dir>` to serve
an existing absolute directory. phpup validates the change with Apache and
reloads it if running. Pass the original `$HOME/phpup/www` path to restore
the default. In `status --json`, `paths.www` reports the configured root
and `urls.phpinfo` is null for custom roots.

With `--json`, the command returns `schema`, `ok`, `code`, `path`, and
`message`. JSON changes require root or cached sudo credentials.

### `version` output

Both scripts answer `version`, and with `--json` they emit a single object and nothing else:

```json
{ "schema": 1, "version": "2.5.6", "script": "ps1" }
```

`script` is `ps1` on Windows and `sh` on macOS/Linux, so a caller can tell which
implementation answered. The same pair appears as `phpup.version` and `phpup.script` in
the `status` payload (section 6), and it is required on both scripts — consumers must not
infer the running version from the components. Each interactive dashboard prints it in the
banner beside the wordmark (`phpup v1.4.0`), and the desktop panel shows it in its About popup.

## 3. Flags

| Flag | PowerShell | Meaning |
|------|-----------|---------|
| `--json` | `-Json` | payload on stdout |
| `--fast` | `-Fast` | `status` only: skip prerequisites and OS caption |
| `--watch N` | `-Watch N` | `status` only: repeat every N seconds as NDJSON, implies JSON |
| `--quiet` | `-Quiet` | suppress human log lines on stderr |
| `--no-color` | `-NoColor` | strip ANSI (auto-off in `--json`, auto-off when not a tty) |
| `--help` | `-Help` | usage |
| `--version` | `-Version` | version line |

`-Offline` stays as-is and is orthogonal.

---

## 4. I/O rules (hard requirements)

1. **stdout carries only the payload.** No banner, no spinner, no colour, no progress.
2. **stderr carries human logs.** Free, once stdout is redirected (see §8).
3. **Never read stdin.** No `Read-Host`, no `read`, in any CLI path. Enforce with a guard that
   throws if an interactive prompt is reached while a verb is active.
4. **Never require a TTY.** `phpup.sh`'s `main()` currently opens with `exec < /dev/tty`;
   CLI mode must skip that.
5. **No ANSI escapes in the payload** in `--json` mode.
6. **`status` must not write to disk.** Today the pre-loop block syncs `services_registered`
   into `config.json`; CLI mode skips that write.

---

## 5. Exit codes

| Code | Meaning |
|-----:|---------|
| 0 | success. For `status`: probe completed, regardless of stack state |
| 1 | operation failed (target state not reached) |
| 2 | usage error (unknown verb or flag) |
| 3 | not installed (verb needs a stack that is absent or incomplete) |
| 4 | elevation required |
| 5 | blocked by a port conflict / another stack holding the port |

`--json` repeats the same code in the payload as `ok` + `code`. Consumers branch on the
numeric code first and the message second.

Rationale for 0 on `status` when the stack is absent: the probe succeeded, "absent" is data
(`install.state`), not an error. Verbs that cannot act return 3.

---

## 6. `status` schema v1

```json
{
  "schema": 1,
  "generated_at": "2026-10-20T12:34:56+11:00",
  "phpup": { "version": "2.5.6", "script": "ps1" },
  "platform": {
    "os": "windows",
    "arch": "x86_64",
    "backend": "direct",
    "distro": "Windows 11 Pro 23H2"
  },
  "install": {
    "path": "C:\\phpup",
    "state": "complete",
    "config_file": "C:\\phpup\\config.json"
  },
  "services": {
    "mode": "service",
    "registered": true,
    "autostart": true
  },
  "components": {
    "apache": {
      "installed": true, "version": "2.4.71", "running": true,
      "pids": [4321], "ports": [80],
      "service": "phpup_Apache", "owned_by_phpup": true, "notes": null
    },
    "php": {
      "installed": true, "version": "8.6.0", "label": "8.6.0", "prerelease": false,
      "running": null, "pids": [], "ports": [],
      "sapi": "apache2handler", "cli_on_path": true, "series_floor": "8.2", "notes": null
    },
    "mariadb": {
      "installed": true, "version": "13.1.2", "running": true,
      "pids": [5122], "ports": [3306],
      "service": "phpup_MariaDB", "owned_by_phpup": true, "notes": null
    },
    "phpmyadmin": {
      "installed": true, "version": "5.2.3", "running": null,
      "pids": [], "ports": [],
      "url": "http://localhost/phpmyadmin", "notes": null
    }
  },
  "urls": {
    "root": "http://localhost/",
    "phpmyadmin": "http://localhost/phpmyadmin",
    "phpinfo": "http://localhost/phpinfo.php"
  },
  "paths": {
    "www": "C:\\phpup\\www",
    "logs": "C:\\phpup\\logs",
    "downloads": "C:\\phpup\\downloads"
  },
  "logs": {
    "apache_error": "C:\\phpup\\logs\\apache_error.log",
    "apache_access": "C:\\phpup\\logs\\apache_access.log",
    "php_errors": "C:\\phpup\\logs\\php_errors.log",
    "mariadb_error": "C:\\phpup\\logs\\mariadb_error.log"
  },
  "prerequisites": {
    "vc_redist": { "ok": true, "version": "14.51.36231", "minimum": "14.51.36231" }
  },
  "ports": [
    { "port": 80,   "listening": true,  "ours": true,  "owner": "httpd (PID 4321)" },
    { "port": 3306, "listening": true,  "ours": true,  "owner": "mariadbd (PID 5122)" }
  ],
  "warnings": [],
  "errors": []
}
```

### Field rules

- **Every declared key is always present.** Unknown or not-applicable values are `null`,
  never omitted. Consumers index blindly, no defensive `??`.
- `components.php.running` is `null` where "running" is meaningless (mod_php inside Apache,
  or CLI-only). Use `sapi` to interpret: `apache2handler`, `fpm`, `cli`.
- `pids` and `ports` sorted ascending, unique.
- `ports` covers only the stack's ports (80, 3306, plus configured overrides), not a
  full socket dump.
- `prerequisites` is `null` on macOS/Linux.
- `backed` enums: `services.mode` = `none` | `process` | `service` | `mixed`;
  `install.state` = `absent` | `partial` | `complete`;
  `platform.backend` = `direct` | `brew` | `apt` | `pacman` | `ports`.
- `warnings` / `errors` entries: `{ "code": "...", "component": "...|null", "message": "human text" }`.
  Codes in v1: `port_conflict`, `services_not_registered`, `stack_partial`,
  `php_prerelease`, `vc_redist_missing`, `php_not_on_path`, `php_apache_module_missing`,
  `foreign_stack_detected`.
- `generated_at` is ISO-8601 with UTC offset. Consumers exclude it from equality checks.

### Evolution

Additive changes only within `schema: 1`. Renames, removals, or enum changes require
`schema: 2`, and the consumer must then refuse to guess. A panel built against schema 1
should warn, not crash, if it sees a higher schema.

---

## 7. `start` / `stop` / `restart` semantics

- **Idempotent.** `start` when already running: exit 0, `changed: false`.
- **Port precheck** reuses the existing `Assert-StackPortsFree` /
  `check_stack_ports_free` logic, exempting phpup's own processes. Conflict: exit 5,
  `code: "port_conflict"`, and no start is attempted.
- **Bounded wait inside the verb.** Apache health check plus MariaDB readiness, then report
  the final observed state. The GUI does not blind-poll after a verb.
- **Never prompt for service registration.** If unregistered, start in process mode and
  emit `services_not_registered`. That is the interactive state-D path minus the question.
- **Elevation.** Windows service mode and service registration need admin. If needed and
  absent: exit 4, `code: "elevation_required"`, message names the action. The GUI relaunches
  elevated.
- **Verb payload:**

```json
{
  "schema": 1,
  "ok": true,
  "code": null,
  "action": "start",
  "changed": true,
  "components": { "apache": { "...": "post-state" } },
  "warnings": [],
  "errors": []
}
```

`components` is the same shape as `status.components` after the action, so the GUI repaints
from the verb response without a second call.

---

## 8. Implementation notes

### phpup.ps1

- Param block becomes: `[Parameter(Position=0)][string]$Command`, `[switch]$Json`,
  `[switch]$Fast`, `[switch]$Quiet`, `[switch]$NoColor`, plus the existing `[switch]$Offline`.
- Dispatch immediately after the config load and path derivation (~line 3440), **before**
  `while ($true) { Show-Dashboard ... }`, then `exit $code` there so the trailing `Pause`
  never runs.
- `$OS_CAPTION = (Get-CimInstance Win32_OperatingSystem).Caption` at line 24 executes on
  every invocation (~150-300ms). Move it behind a lazily-called `Get-PlatformCaption`, used
  by the dashboard and by full `status` only.
- Skip the pre-loop config sync write when `$Command` is set (it can call `Save-Config`).
- stdout is already clean: `Write-Host` writes to the information stream, not stdout. Emit
  the payload with `Write-Output` only. `ConvertTo-Json -Depth 6 -Compress` for one line.
- Derivation sources, all existing: `Test-*-Installed`, `Get-*-Version`, `Test-*-Running`,
  `Test-ServicesInstalled`, `Test-TcpPortListening`, `Get-PortHolderName`,
  `Test-VcRedistInstalled`, `Get-VcRedistVersion`, `Get-Config`.
- **PID filtering gap:** `Test-ApacheRunning` matches any `httpd` on the machine. For the
  payload, filter `Get-Process` results by `ExecutablePath` starting with `$BASE` and set
  `owned_by_phpup: false` when a listener on 80/3306 belongs to someone else.

### phpup.sh

- `main()` opens with `exec < /dev/tty`. Add `parse_args "$@"` before it; for CLI verbs skip
  the tty reconnect entirely.
- Redirect at CLI entry, so the existing `print_*` helpers land on stderr with zero edits:

  ```bash
  exec 3>&1 1>&2      # fd3 = original stdout (payload), fd1 = stderr from here on
  ... verb runs, human output goes to stderr ...
  printf '%s\n' "$json" >&3
  ```

- Derivation sources: `detect_all` (sets `STACK` and version globals), `is_service_running`,
  `tcp_port_listening`, `port_holder_label`, `load_config`, and `USE_APT` / `USE_PACMAN` / `USE_PORTS` for
  `platform.backend`.
- **Naming trap:** `config.json`'s `mariadb_port` and `php_port` hold MacPorts *port names*
  (`mariadb-13.1`, `php86`), not TCP port numbers. Do not map them to numeric ports. Map to
  the component's `version`, and report TCP `3306` for `ports`. Renaming those keys is a
  later config migration, not v1.
- **MariaDB log path differs per backend:** MacPorts writes
  `${PORT_PREFIX}/var/log/${MARIADB_PORT}/mariadb_error.log`; brew, apt, and pacman use
  `${LOGS_DIR}/mariadb_error.log`. `status` reports the path it would actually tail.

---

## 9. Performance budget (as measured, not as hoped)

| Path | Target | Measured |
|------|--------|----------|
| `status --fast --json`, Windows, one process per call | ≤ 400ms | **1.15s** (0.85s of that is PowerShell startup) |
| `status --fast` tick inside `--watch`, Windows | — | **237ms** |
| `status --json` full, Windows | ≤ 800ms | **2.0s** |
| `status --fast --json`, Linux | ≤ 150ms | **340ms** |

The Windows numbers are dominated by `pwsh` process startup (~850ms), which no amount of
lazy loading can remove. That is why `--watch` exists: at a 2s interval, one process per poll
would hold roughly 40% of a core just starting up, whereas a resident `--watch` costs about
12%, and at a 3s interval about 8%.

What the lazy work removed: `Get-CimInstance` OS caption (530-1100ms, now a registry read at
~2ms), `Get-NetTCPConnection` (3.8s, now a .NET listener enumeration at ~60ms), the duplicate
VC++ registry scan (~400ms), and three binary version probes (`httpd -v` alone is 579ms).
Full status on Windows went from 5.7s to 2.0s; `status` on Linux from 0.74s to 0.34s.

Fast path avoids `Get-CimInstance`, full `netstat -ano`, `sc queryex` and all binary probes,
including the `php.exe -v` fork it used to pay on every tick to choose between `php7_module`
and `php_module` for a version `config.json` already held.

GUI cadence: run `--watch 2` (or 3) as the poll source and take a full `status --json` every
30s for prerequisites and the OS caption.

---

## 10. Versioning and docs

- `phpup.ps1` → **2.5.6**, `phpup.sh` → **1.4.0** (patch increments move the last digit; the
  middle digit is a feature milestone, as with the Arch backend).
- CHANGELOG entries, newest first.
- README gains a short **Automation** section with the two invocation lines above.
- This contract lives in `.junk/` until implemented, then promotes to `docs/CLI.md`.

---

## 11. Test checklist (before merge)

1. **stdout purity:** `... status -Json | python -c "import json,sys; json.load(sys.stdin)"`
2. **no tty:** `timeout 10 ~/phpup/phpup.sh status --json < /dev/null`; Windows via
   `-RedirectStandardInput NUL`.
3. **no prompt:** every verb with stdin closed and a 10s timeout; none may hang.
4. **idempotency:** `start` twice, second reports `changed: false`, exit 0.
5. **exit codes:** `stop` with the stack absent → 3; `start` with port 80 held by a foreign
   process → 5; service-mode `stop` unelevated → 4.
6. **schema:** key set matches §6; absent component → `installed: false` plus nulls.
7. **no disk writes from `status`:** record `config.json` mtime before and after.
8. **interactive regression:** no args still renders the dashboard and handles
   `I U R S D Q fu` exactly as before.

---

## 12. Decisions (settled)

1. `status` returns **0** on a machine with no stack, with `install.state: "absent"`. Exit 3 is
   reserved for verbs that cannot act. Confirmed.
2. **Registered services are reported on every platform**, not just Windows:
   `services.registered` plus a `services.items[]` array of `{name, registered, enabled}`.
   On apt that is the `apache2` / `mariadb` units and their `is-enabled` state; on pacman
   (Arch/Omarchy) that is `httpd` / `mariadb`; on brew and MacPorts it is the presence of the
   launchd plists.
3. **`--watch` is in v1**, because measurement forced the decision: process startup is
   0.85s on Windows, so a GUI polling with one process per tick would burn real CPU. `--watch`
   holds one process open and emits one NDJSON line per interval. Everything expensive is
   lazy: OS caption, version probes, prerequisite scans.

---

## 13. `switch` (stack handover)

**Status:** implemented in `phpup.ps1` (Windows) and `phpup.sh` (macOS, Linux), released in
2.5.6 and 1.3.5. `--to off` is not implemented on either script.

**Purpose:** hand ports 80 and 3306 to a foreign stack (XAMPP) and take them back, so a user
can close phpup and work in the stack their older projects already live in. It moves port
ownership and nothing else.

```
phpup.ps1 switch                                # who owns 80/3306, and what is registered
phpup.ps1 switch --add --path C:\xampp          # register a root, leave the ports alone
phpup.ps1 switch --to xampp --path C:\xampp     # register on first use, then hand over
phpup.ps1 switch --to xampp                     # hand over to the registered alias
phpup.ps1 switch --to phpup                     # take the ports back
phpup.ps1 switch --list                         # registered foreign stacks
phpup.ps1 switch --remove --path C:\xampp       # unregister a root (refused while it holds the ports)
phpup.ps1 switch --to xampp --dry-run           # print the plan, change nothing
```

`--json`, `--quiet` and `--no-color` behave as in §3. `--fast` and `--watch` are status-only
and are rejected here with exit 2 rather than silently ignored.

`--add` registers a root without touching the ports or services, which is what a GUI uses to
list several XAMPP installs before the user picks one. It requires `--path`; a path that is not
a stack returns `code: "usage"`, exit 2, and leaves the registry unchanged. `--add --dry-run`
reports the alias it would use and writes nothing. `to` is always a string and `stack` is always
an array in the payload, on both platforms, so a client parses one shape; `ports` is null only
when the command failed before probing.

`--remove` unregisters a root. It refuses while that root holds the ports —
`C:\xampp holds the ports right now; run switch --to phpup first, then remove it.` — because
removing the record while it owns 80/3306 would leave a stack listening that no payload can
name. Two roots can share a leaf name (`C:\xampp` and `D:\xampp` are both `xampp`), so
`--to <alias>` refuses an ambiguous alias and names the candidates:
`'xampp' matches 2 registered stacks: D:\xampp, C:\xampp. Pass --path to say which one.`
The payload carries `active_path` for exactly this reason: the alias identifies a name, the
path identifies the stack.

A handover also refuses rather than half-committing. If the registry write fails, if a service
start type cannot be read (`sc.exe qc` returning nothing) or cannot be disabled, the switch
stops before phpup's own stack is touched and reports `action_failed` — a refused switch leaves
a working stack, whereas a silently lost start type leaves phpup disabled with nothing on disk
recording why.

### Payload

```json
{
  "schema": 1, "ok": true, "code": null, "action": "switch",
  "to": "xampp", "dry_run": false, "changed": true,
  "active": "xampp", "active_path": "C:\\xampp",
  "stack": [
    {
      "alias": "xampp", "path": "C:\\xampp", "kind": "xampp",
      "apache":  { "version": "2.4.58",  "pid": 1234, "port": 80 },
      "mariadb": { "version": "10.4.32", "pid": 5678, "port": 3306 },
      "php": "8.2.19", "htdocs": "C:\\xampp\\htdocs"
    }
  ],
  "ports": {
    "80":   { "state": "foreign", "owner": "httpd (PID 1234)" },
    "3306": { "state": "foreign", "owner": "mysqld (PID 5678)" }
  },
  "steps": ["stop phpup apache and mariadb", "set phpup_Apache and phpup_MariaDB to disabled"],
  "warnings": ["The foreign stack is not a Windows service, so after a reboot nothing will be listening until it is started again."],
  "errors": []
}
```

`active` is the alias the handover record names, or null when phpup holds the ports;
`active_path` is the root that actually holds them. `ports.*.state` is one of `phpup`,
`foreign`, `other`, `unknown`, `free`. `unknown` means
something is listening but its executable cannot be identified, and the verb will refuse to
act on it.

### Semantics

- **Idempotent.** If the target already holds the ports, exit 0 with `changed: false`.
- **Exit 5** when a port is held by a stack phpup cannot attribute. It never kills by port;
  stops are filtered by executable path, and a process whose path cannot be read is reported
  rather than killed.
- **Exit 4** when registered services need their start type changed and the shell is not
  elevated.
- **Exit 1** when the handover ran but the target never started listening. The message names
  the likely causes (a UAC prompt, a port error) and says to start it by hand.
- **`--dry-run` has no side effects at all**, including no service reads and no config write.

### macOS and Linux

- **The stack is identified by its directory, not a label.** `xamppfiles/xampp`,
  `xamppfiles/bin/apachectl` and `xamppfiles/bin/mysql.server` must exist and be executable. A
  directory without `xamppfiles` is treated as XAMPP-VM and refused: its stack lives inside a VM
  and never binds the host's 3306.
- **Startup uses the stack's own launcher.** macOS runs `xampp startapache|startmysql` (never bare
  `start`, which also brings up ProFTPD) and disables any launchd agent whose command line
  references the stack path, found by path because the labels are user-created and vary. Linux
  drives `/opt/lampp` and records `systemctl is-enabled` for `apache2`/`mariadb`, so boot state is
  restored rather than assumed.
- **Attribution does not need root.** macOS runs Apache as root/`daemon` and MySQL as `_mysql`,
  where an unprivileged `lsof` reports an ownerless listener; when the listener's path cannot be
  read, the named stack is asked whether one of its own daemons is running, matched by binary
  path. `--list` still prints `unknown` in the owner column for a root-owned listener — that is
  the pid it cannot read, not an unattributed port.
- **Registered stacks live in `~/phpup/foreign_stacks.tsv`** — one line per stack (`alias`, `path`,
  `kind`, and the two saved boot-state columns). It is a separate file because `save_config()`
  regenerates `config.json` wholesale on every install and update, which would drop the key.
- **Handing over needs admin** for the service stop and the foreign stack's start, so run it in a
  terminal where the password prompt can be answered.

### What `switch` will not do

These are design refusals, not omissions:

1. **It never shares or migrates a data directory.** phpup ships MariaDB 13.x; XAMPP ships
   10.4.x. A newer server opening an older datadir performs a one-way upgrade that the old
   binary can never reverse.
2. **It never writes inside the foreign stack.** No `httpd.conf`, `my.ini`, `php.ini`,
   `htdocs` or data changes. It runs the stack's own binaries and nothing more.
3. **It never guesses which foreign stack.** A registered alias or `--path` is required, even
   when exactly one candidate exists.
4. **It does not migrate data.** Importing an old stack's databases is a separate, one-way
   adopt feature with its own verification.

### State it keeps

Registered stacks live in a registry alongside the stack: `foreign_stacks` in `config.json` on
Windows, and `foreign_stacks.tsv` (one `alias<TAB>path<TAB>kind<TAB>saved_apache<TAB>saved_mariadb`
line) on macOS and Linux. The shell side uses its own file because `save_config()` regenerates
`config.json` wholesale on every install and update, so a key added there would be dropped by an
unrelated run.

A handover records the boot state it released on that stack's entry (`saved_start` on Windows,
the two `saved_*` columns here), so switching back restores what the user actually had rather
than assuming auto-start. On Windows that is the service start type read with `sc.exe qc`; on
apt and pacman it is `systemctl is-enabled`; on macOS there is nothing to record because `brew services stop`
unloads the job outright. The record is cleared for a stack once the ports are handed back.

### Platform note

Windows drives `sc.exe qc`/`config` and starts XAMPP's own `httpd.exe` and `mysqld.exe` directly
(the `.bat` launchers run in the foreground and expect their window to stay open).

macOS drives `/Applications/XAMPP/xamppfiles/xampp startapache|startmysql` (never bare `start`,
which also brings up ProFTPD), finds launchd agents by the path they reference rather than by
label, and treats a directory without `xamppfiles` as XAMPP-VM, which cannot be handed over at
all because its stack lives inside a VM and never binds the host's 3306.

Linux drives `/opt/lampp lampp startapache|startmysql` and records `systemctl is-enabled` for
`apache2` (apt) or `httpd` (pacman) and `mariadb` so it can disable them at boot during the handover and restore them after.

On macOS the port probe trusts `port_owner_active()` before any listener path: Apache runs as
root (invisible to an unprivileged `lsof`) and the MariaDB binary lives in the brew prefix rather
than under `~/phpup`, so path matching alone would misreport phpup's own stack.

---

## 14. `backup` (portable dump)

```
phpup backup [--json] [--quiet]
```

Writes one file to `~/phpup/dumps/phpup-backup-<mariadb-version>-<timestamp>.sql` and prints its path. Same code as the dashboard's **B** key: the application databases as data, the users as `CREATE USER` / `GRANT` statements, routines, events and triggers, taken from a consistent snapshot of the running server with the active backend's own client tools.

The `mysql` schema is deliberately excluded. Its grant tables do not survive a version jump, which is the whole reason the accounts travel as SQL instead.

Requires a running MariaDB: `start` first if it is stopped. A dump smaller than 512 bytes is treated as a failure, deleted, and reported as one, so a broken file is never left looking like a backup.

Payload (`--json`):

```json
{
  "schema": 1,
  "ok": true,
  "code": null,
  "file": "/home/dafa/phpup/dumps/phpup-backup-10.11.14-20261128-211748.sql",
  "mariadb_version": "10.11.14",
  "databases": 4,
  "users": 4,
  "grants": 11,
  "bytes": 42205
}
```

On failure `ok` is `false`, `code` is `not_installed` or `action_failed`, and `error` carries the reason. Exit codes follow §5: `0` written, `1` the dump did not complete or MariaDB is stopped, `3` the stack is not installed, `2` for `--fast` or `--watch`, which this verb does not accept.

`--quiet` suppresses the human output; the file path is still on stdout in human mode, which is what a script wants:

```bash
f=$(phpup backup --quiet) && echo "backed up to $f"
```

Restoring is not a verb: the file is ordinary SQL, and any client applies it.

```bash
mysql -u root < ~/phpup/dumps/phpup-backup-<version>-<timestamp>.sql
```

---

## 15. `restore` (hidden)

```
phpup restore [<number>] [--dry-run] [--json] [--quiet]      # sh
phpup.ps1 restore [<number>] [-DryRun] [-Json] [-Quiet]      # PowerShell
phpup restore <file name>
```

Deliberately absent from `help` and from the dashboard: it replaces live databases. It is documented here so that anyone who goes looking for it finds the rules.

`phpup restore` with no argument lists the files in `~/phpup/dumps/`, newest first, with date, size and contents:

```
  #   DATE        SIZE     FILE                                       CONTENTS
  1   28/11/2026  44K      phpup-backup-10.11.14-20261128-213839.sql  5 databases, 4 users
```

`phpup restore 1` picks that row, `phpup restore phpup-backup-...sql` names it, and a path outside the dumps directory is not accepted.

Three rules it does not bend:

- **It never chooses a file for you.** The newest dump is usually the one just taken, which is the worst thing to restore by accident.
- **It takes a safety copy first** and refuses to continue if that copy cannot be written. Restoring replaces the databases the file contains.
- **It asks for the word `yes`**, not a keystroke, and anything else cancels with exit 1 and nothing changed.

`--dry-run` lists what the file would create (databases, tables, accounts) and stops. Accounts are applied so that a dump restores into a server that already has them: the sh script rewrites `CREATE USER` to `CREATE USER IF NOT EXISTS` in the stream, and the Windows script runs the client with `--force` and then requires every database named in the file to exist, treating any error other than an account collision as a failure. Same outcome, same exit codes, on both.

Payload (`--json`), listing:

```json
{"schema": 1, "ok": true, "dumps": [{"file": "...", "date": "28/11/2026", "databases": 5, "users": 4, "bytes": 43105}]}
```

and restoring:

```json
{"schema": 1, "ok": true, "file": "...", "safety_copy": "...", "databases": 5, "users": 4}
```

Exit codes: `0` restored or listed, `1` cancelled, failed, or MariaDB stopped, `2` no such file, `3` stack not installed.

---

## 16. `apps` (macOS/Linux)

```
phpup apps [--json] [--quiet]
```

Lists the projects under the active website root (`paths.www`), at most 100, as JSON on stdout with `--json`:

```json
{"schema": 1, "apps": [{"name": "chirper", "public": true, "entry": null}, {"name": "legacy", "public": false, "entry": "index.htm"}]}
```

A folder is listed when it has `index.php` or `index.html` at its top level or under `public/`, or an `index.htm` at either level. Dot folders, control characters in names and names over 255 characters are skipped. `public` is `true` when the launch address is the `public/` folder; it is `false` when a root `.htaccess` rewrite serves the project from its root, which covers a catch-all `RewriteRule (.*) public/$1 [L]` (Trongate's pattern), `RewriteRule ^$ public/ [L]` and `RewriteRule ^index\.htm$ public/index.htm [L]`. An assets-only rule such as `RewriteRule ^assets/(.*)$ public/assets/$1 [L]` does not count as routing the entry point. `entry` is `"index.htm"` when that is the entry point, otherwise `null`.

Without `--json` it prints one name per line. Exit codes: `0` ok, `2` usage.

## 17. `service` (pacman)

```
phpup service start|stop apache|php|mariadb
```

Starts or stops one unit on the pacman backend: `httpd.service`, `mariadb.service`, or the FPM unit for the active PHP slot (`php-fpm.service` or `php-fpm-legacy.service`). Starting Apache or MariaDB is refused with exit `5` while another stack holds its port. A PHP slot that is not installed, or a unit that is not loaded, exits `3` before anything changes.

There is no `--json` payload for this verb. Exit codes: `0` ok, `1` not the pacman backend or `systemctl` failed, `2` usage or unknown component, `3` not installed or unit unavailable, `5` port conflict.

## 18. `dashboard` (macOS/Linux)

```
phpup dashboard [install|update|backup|website-root|delete|fu]
```

Opens the interactive terminal dashboard and, when an action is named, runs that dashboard command first. With no argument it opens the dashboard prompt. The actions are interactive, so this verb is for a terminal rather than a pipe; an unknown action or extra arguments exit `2`.
