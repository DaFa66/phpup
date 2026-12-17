# phpup on Linux

> Native `apt` (Debian/Ubuntu) and `pacman` (Arch Linux / Omarchy) web stack.
> Apache, PHP-FPM, MariaDB, and phpMyAdmin — installed, configured, and ready to use.

## Prerequisites

- **Debian or Ubuntu** (including WSL2) — uses `apt`
- **Arch Linux or Omarchy** — uses `pacman`
- **sudo access** — phpup installs system packages and writes to `/etc`
- **curl** — installed automatically if missing

## Quick Start

```bash
if ! command -v curl &> /dev/null; then if command -v apt &> /dev/null; then sudo apt install -y curl; else sudo pacman -S --needed --noconfirm curl; fi; fi && source <(curl -fsSL https://raw.githubusercontent.com/DaFa66/phpup/HEAD/phpup.sh)
```

The script auto-detects your Linux distribution and uses the native package manager (`apt` on Debian/Ubuntu, `pacman` on Arch/Omarchy). After launching, press **I** to install. On subsequent runs the script remembers your setup and goes straight to the dashboard.

## Architecture

phpup on Linux uses the system package manager directly — no Homebrew, no third-party package managers. The script auto-detects the platform at runtime:

| Backend | Package manager | Platforms | Apache unit | Web user |
|---------|:--------------:|-----------|:-----------:|:--------:|
| apt | `apt-get` / `dpkg` | Debian, Ubuntu (native + WSL2) | `apache2` | `www-data` |
| pacman | `pacman` | Arch Linux, Omarchy (and Arch derivatives) | `httpd` | `http` |

PHP is served through **Apache + PHP-FPM** (`mod_proxy_fcgi`), not the legacy `mod_php` Apache module. On apt it routes to `phpX.Y-fpm` (`/run/php/phpX.Y-fpm.sock`); on Arch/Omarchy it routes to `php-fpm` (`/run/php-fpm/php-fpm.sock`) or `php-fpm-legacy` (`/run/php-fpm-legacy/php-fpm.sock`). phpup migrates existing `mod_php` stacks automatically on the next version switch.

> **Why native packages, not Homebrew on Linux?** Homebrew on Linux ARM64 has poor bottle coverage and is unofficial and fragile for system services. `apt` and `pacman` are the native package managers with reliable binary package availability and full systemd integration.

## What Gets Installed

### Debian / Ubuntu (`apt`)

| Component   | apt Package(s)                                    | Config Location                        |
| ----------- | ------------------------------------------------- | -------------------------------------- |
| **Apache**  | `apache2`                                         | `/etc/apache2/sites-available/000-default.conf` |
| **MariaDB** | `mariadb-server` (latest via [mariadb.org repo](https://mariadb.org/download/)) | `/etc/mysql/mariadb.conf.d/50-server.cnf` |
| **PHP**     | `php8.x-cli` + `php8.x-fpm` versioned packages (via [ondrej/php repo](https://deb.sury.org/)) | `/etc/php/{version}/fpm/php.ini` |
| **phpMyAdmin** | Tarball from [phpmyadmin.net](https://www.phpmyadmin.net/) | `/etc/phpmyadmin/conf.d/phpup.php` |

phpup adds two external apt repositories for the latest versions:
- **[ondrej/php](https://deb.sury.org/)** — provides PHP 8.2 through latest stable (currently 8.6), kept current by the repo maintainer
- **[MariaDB.org](https://mariadb.org/download/)** — provides the latest stable MariaDB series instead of the distro default

Both repos support `x86_64` and `arm64`.

### Arch Linux / Omarchy (`pacman`)

The pacman backend was contributed by [Jonas (sasin91)](https://github.com/sasin91).

Arch official repositories already carry current rolling releases — no third-party repositories are needed:

| Component   | pacman Package(s)                                 | Config Location                        |
| ----------- | ------------------------------------------------- | -------------------------------------- |
| **Apache**  | `apache` (`httpd.service`)                        | `/etc/httpd/conf/httpd.conf` + `/etc/httpd/conf/conf.d/` |
| **MariaDB** | `mariadb` (rolling latest; also detects `mariadb-lts`) | `/etc/my.cnf.d/99-phpup.cnf` |
| **PHP**     | `php`, `php-fpm`, `php-gd`, `php-sqlite`, `php-sodium` (and `php-legacy*` for `fu` switching) | `/etc/php/php.ini` (or `/etc/php-legacy/php.ini`) |
| **phpMyAdmin** | Tarball from [phpmyadmin.net](https://www.phpmyadmin.net/) (fallback: `phpmyadmin`) | `/etc/phpmyadmin/conf.d/phpup.php` |

#### Arch & Omarchy specifics

- **Systemd hardening drop-ins:** Arch's stock `httpd.service`, `php-fpm.service`, `php-fpm-legacy.service`, and `mariadb.service` ship `ProtectHome=on`/`true`. Rather than editing package-owned units under `/usr/lib/systemd/system/`, phpup writes drop-in overrides under `/etc/systemd/system/<unit>.service.d/phpup.conf` (`ProtectHome=off`/`false` and `ReadWritePaths`) so Apache, PHP-FPM, and MariaDB can serve `~/phpup/www` and write `~/phpup/sessions`, `~/phpup/logs`, and `/var/lib/phpmyadmin/tmp`. All phpup drop-ins are removed cleanly on Delete (`D`).
- **MariaDB initialization:** Arch does not initialize `/var/lib/mysql` at package install time; phpup runs `mariadb-install-db --user=mysql --basedir=/usr --datadir=/var/lib/mysql` automatically when `/var/lib/mysql` is empty (and never wipes an existing populated data directory).
- **Rolling-release updates (`U`):** Update checks use `checkupdates` (when installed) so `/var/lib/pacman/sync` is never synced without upgrading. Applying updates runs a full system upgrade (`pacman -Syu` — never a partial `-Sy <pkg>` upgrade) so shared libraries stay in sync. On Omarchy, upgrades delegate to `omarchy-update-pacman` so systemd upgrades run in a PID 1 scope and cannot terminate the transaction.
- **Omarchy `mise` PHP shims:** If you previously installed PHP through `omarchy-install-dev-env` (`~/.local/share/mise/shims/php`), phpup ignores the mise shim during stack detection (`pacman -Qo` ownership check) and notifies you in `manage_path` if the shim shadows `/usr/bin/php` on `PATH`.
- **PHP switching (`fu`):** Use this command to switch between the current `php` and LTS `php-legacy` slots. Routine updates keep the selected slot. Switching installs missing packages, updates `/etc/httpd/conf/conf.d/phpup-php-fpm.conf`, toggles the FPM service, and manages the `/usr/local/bin/php` symlink for legacy, with automatic rollback on failure.

## Directory Layout

phpup uses standard Linux system paths:

```
~/phpup/
├── www/             # ← Your websites go here
│   └── phpinfo.php  # (auto-created test file)
├── logs/            # Apache access/error logs
├── sessions/        # PHP session store (see Session Store)
└── data_backup/     # (created on delete — MariaDB databases preserved)

System paths (managed by apt):
/etc/apache2/                        # Apache configuration
/etc/apache2/conf-available/phpup-php-fpm.conf   # Apache ↔ FPM wiring
/etc/php/{version}/fpm/php.ini      # PHP configuration (FPM runtime)
/etc/php/{version}/cli/php.ini      # PHP configuration (CLI)
/etc/mysql/mariadb.conf.d/          # MariaDB configuration
/etc/phpmyadmin/conf.d/             # phpMyAdmin overrides
/var/lib/phpmyadmin/tmp/            # phpMyAdmin template cache
/usr/share/phpmyadmin/              # phpMyAdmin web files
/var/lib/mysql/                     # MariaDB data directory
~/phpup/config.json                # phpup persistent config (co-located with stack)

System paths (managed by pacman on Arch / Omarchy):
/etc/httpd/conf/httpd.conf                       # Apache configuration
/etc/httpd/conf/conf.d/phpup-php-fpm.conf        # Apache ↔ FPM wiring
/etc/httpd/conf/conf.d/phpup-phpmyadmin.conf     # phpMyAdmin alias
/etc/php/php.ini (or /etc/php-legacy/php.ini)    # PHP configuration (CLI + FPM)
/etc/my.cnf.d/99-phpup.cnf                       # MariaDB log override
/etc/systemd/system/{httpd,mariadb,php-fpm}.service.d/phpup.conf  # ProtectHome drop-ins
/etc/phpmyadmin/conf.d/phpup.php                 # phpMyAdmin overrides
/var/lib/phpmyadmin/tmp/                         # phpMyAdmin template cache
/usr/share/phpmyadmin/                           # phpMyAdmin web files
/var/lib/mysql/                                  # MariaDB data directory
```

## What the Installer Configures

### Apache (apt — Debian / Ubuntu)

- Port 80, bound as root via `systemctl`
- DocumentRoot set to `~/phpup/www` with `<Directory>` grant
- Home directory made world-executable so `www-data` can traverse to `~/phpup/www`
- `mod_rewrite` enabled with `AllowOverride All` — `.htaccess` rewrites work out of the box
- **PHP wired via PHP-FPM**: managed conf at `/etc/apache2/conf-available/phpup-php-fpm.conf` routes `.php` requests through `mod_proxy_fcgi` to the active version's FPM socket (`/run/php/phpX.Y-fpm.sock`)
- `proxy` + `proxy_fcgi` modules enabled, legacy `mod_php` (`libapache2-mod-php*`) disabled
- phpMyAdmin alias at `/phpmyadmin`

### Apache (pacman — Arch / Omarchy)

- Port 80 under `httpd.service`, with `DocumentRoot` and a matching `<Directory>` grant for `~/phpup/www`
- Home directory made world-executable so the `http` user can traverse to `~/phpup/www`
- `rewrite`, `proxy` and `proxy_fcgi` enabled in `/etc/httpd/conf/httpd.conf`; the managed `/etc/httpd/conf/conf.d/phpup-php-fpm.conf` routes `.php` to the active slot's socket (`/run/php-fpm/php-fpm.sock` or `/run/php-fpm-legacy/php-fpm.sock`)
- Apache logs routed to `~/phpup/logs/`
- phpMyAdmin alias written to `/etc/httpd/conf/conf.d/phpup-phpmyadmin.conf`

### PHP

- **Extensions:** `curl`, `fileinfo`, `gd`, `intl`, `mbstring`, `mysql`, `sqlite3`, `xml`, `zip`, `bcmath`, `bz2` — on apt they are separate packages auto-enabled; on Arch `php-gd`, `php-sqlite` and `php-sodium` are installed and the extensions are enabled in `/etc/php/php.ini` (or `/etc/php-legacy/php.ini`) without duplicating entries
- `display_errors = On`
- Upload limits: 50 MB files, 300s timeout (suitable for phpMyAdmin imports)
- OPCache enabled with JIT
- `session.gc_maxlifetime = 14400` (4 hours, matches phpMyAdmin session timeout)
- Sessions stored in `~/phpup/sessions/` rather than the shared system store
- PHP runs as **PHP-FPM**: on apt `phpX.Y-fpm` with `update-alternatives` for the CLI default; on Arch `php-fpm` or `php-fpm-legacy`, with `/usr/local/bin/php` pointing at the legacy binary when `php-legacy` is selected (`/usr/bin/php` stays pacman-owned)

#### Session Store

PHP writes its sessions to `session.save_path`. The Debian/Ubuntu default is
`/var/lib/php/sessions`, a store every PHP application on the host writes to as
`www-data` (the Arch user is `http`), so two projects can read each other's session data and a session key
left behind by one app can break the next one to run.

The installer sets:

```ini
session.save_path = "/home/<user>/phpup/sessions"
```

and creates the directory, owned by you with group `www-data` (apt) or `http`
(pacman) and mode `2775`, so PHP-FPM can write to it while you keep ownership.
Reload the FPM service after a change: `sudo systemctl reload php8.5-fpm` (apt)
or `sudo systemctl reload php-fpm` / `php-fpm-legacy` (Arch).

The stack serves through PHP-FPM, so `.htaccess` cannot override these. An app
that needs its own session cookie gets a dedicated pool with
`php_admin_value[session.name]`, plus `php_admin_value[session.save_path]` if it
should have its own store.

### MariaDB

- Data directory initialized with blank root password
- Auth switched from `unix_socket` to `mysql_native_password` so phpMyAdmin can connect over TCP
- Error log configured with `[mysqld]` group header
- Data dir is never wiped: if blank-root auth can't be confirmed, phpup warns and leaves it untouched
- On Arch, `/var/lib/mysql` is initialized with `mariadb-install-db --user=mysql --basedir=/usr --datadir=/var/lib/mysql` when it is empty

### phpMyAdmin

- Installed from the official tarball; on Arch it falls back to the `phpmyadmin` package if the tarball cannot be installed, and on apt the tarball avoids `dbconfig-common` complications
- conf.d override at `/etc/phpmyadmin/conf.d/phpup.php` — survives delete
- `AllowNoPassword` enabled for root login
- Version check disabled, 4-hour session timeout
- Template cache directory configured at `/var/lib/phpmyadmin/tmp` (outside systemd's read-only `/usr` — see Troubleshooting)
- Configuration storage database (`pma`) with bookmark, history, and designer support

## PHP Version Switching (`fu`)

The hidden **`fu`** command switches PHP versions. On Debian/Ubuntu it uses the [ondrej/php repository](https://deb.sury.org/); select a version from the numbered list (8.2 → latest stable), and the previous PHP stays installed so switching back is another `fu`.

On Arch Linux / Omarchy, `fu` switches between the two co-installable official slots, `php` (current rolling release) and `php-legacy` (older branch, currently 8.3). It installs any missing slot packages, rewrites `/etc/httpd/conf/conf.d/phpup-php-fpm.conf`, toggles `php-fpm` ↔ `php-fpm-legacy`, and manages `/usr/local/bin/php` for the legacy slot (`/usr/bin/php` stays pacman-owned). Routine `U` updates keep the selected slot.

**Partial stack?** If one or more components are missing (a failed `fu` apply, a manually deleted directory, an interrupted install, or a removed PHP extension package such as `php-gd`, `php-sqlite` or `php-sodium`), the dashboard shows a **partial stack detected** notice and Install recovers only what's missing — websites, databases, and settings are preserved.

`fu` handles:
- Installing the new versioned packages (`phpX.Y-cli` + `phpX.Y-fpm` on apt; `php-*` or `php-legacy-*` slot packages on Arch)
- Switching the FPM service (`systemctl` stop old `phpX.Y-fpm` → start new; `php-fpm` ↔ `php-fpm-legacy` on Arch)
- Re-wiring Apache to the active version's FPM socket (idempotent conf rewrite)
- Switching the CLI default (`update-alternatives --set php` on apt; `/usr/local/bin/php` shim on Arch)
- Re-applying PHP configuration to both `cli` and `fpm` INIs

**Migrating from a legacy mod_php stack (apt)?** Selecting the already-active version in `fu` still runs the migration — FPM packages are installed, Apache is rewired to the FPM socket, and `mod_php` is disabled. No separate migration step needed. Arch's stock Apache does not ship `mod_php`, so there is nothing to migrate.

**Failure safety:** if the FPM service fails to start or verify after a switch, the whole stack rolls back — FPM service, Apache wiring, and the CLI alternative are restored to the previous version.

## Service Management

phpup uses `systemctl` for service management:

| Dashboard Key | Action |
| ------------- | ------ |
| **R** | Restart Apache + MariaDB + active PHP-FPM (`systemctl restart`) |
| **S** | Toggle — stops if running, starts if stopped (all FPM versions stopped explicitly — systemd's `php*-fpm` glob is unreliable) |

On the pacman backend the CLI can control one service on its own. The Omarchy bar menu uses this verb for its service rows:

```bash
phpup service start|stop apache|php|mariadb
```

`apache` is `httpd.service`, `mariadb` is `mariadb.service`, and `php` is the FPM unit for the active slot (`php-fpm.service` or `php-fpm-legacy.service`). Starting Apache or MariaDB is refused while another stack holds its port. See [`docs/CLI.md`](CLI.md) §17.

## Why PHP-FPM over mod_php?

phpup moved Linux from the legacy `mod_php` Apache module to **Apache + PHP-FPM**. Benchmarks (identical PHP workload, same load tool, on the same hardware) show the shape of the difference:

| Concurrency | PHP-FPM | mod_php |
| ----------- | ------- | ------- |
| 10 | 647 RPS | 692 RPS |
| 50 | 620 RPS | 694 RPS |
| 100 | 675 RPS | 642 RPS |

- **Raw throughput is a wash** (within ~12%; mod_php edges ahead at low concurrency because the FastCGI proxy hop is a small per-request cost)
- **FPM wins on robustness**: at 100 concurrent requests, the mod_php Apache exhausted its prefork workers and died mid-benchmark; FPM took the same load and stayed up
- **Memory footprint**: mod_php loads the full PHP interpreter into every Apache worker; FPM keeps Apache workers lean with a dedicated PHP pool — less memory pressure, especially on modest hardware (WSL2 included)
- PHP itself runs the same Zend engine either way — the gains are process isolation, memory, and concurrency behaviour, not raw execution speed

## Safe Delete

Pressing **D**:
- Backs up MariaDB data to `~/phpup/data_backup/`
- Removes packages (`apt remove` on Debian/Ubuntu, `pacman -Rs` on Arch)
- Purges runtime state (`/var/lib/apache2`, `/var/lib/php`, `/var/lib/phpmyadmin`, `/var/lib/mysql`) and phpup's Arch systemd drop-ins, Apache conf.d snippets and `/usr/share/phpmyadmin`
- Keeps `~/phpup/www/` and `~/phpup/data_backup/` untouched

On reinstall, configs in `/etc` are re-applied automatically. MariaDB data is restored from `data_backup/`.

## Backups

Press **B** to write every database and every account to a single file, `~/phpup/dumps/phpup-backup-<version>-<timestamp>.sql`. The file holds the application databases as data, and the users as `CREATE USER` / `GRANT` statements rather than rows copied out of the `mysql` schema, so it restores into a different MariaDB version. It uses the active backend's own client tools, takes a consistent snapshot of a running server, and declines to run while MariaDB is stopped.

```bash
mysql -u root < ~/phpup/dumps/phpup-backup-<version>-<timestamp>.sql
```
From a script: `phpup backup` writes the same file and prints its path, and `phpup backup --json` returns the path, version, database and user counts, and byte size.

Restoring is a hidden command, deliberately absent from this dashboard and from `help`: `phpup restore` lists the dumps with their dates and contents, and `phpup restore 1` (or a file name) applies one, but only after taking a safety copy and asking for the typed word `yes`. `--dry-run` shows what the file would create.

## Configuration

phpup keeps a persistent config at **`~/phpup/config.json`** — co-located with the stack so the config travels with the install folder. It's written on install, update, version switch, and delete, and read at startup.

```json
{
  "install_path": "/home/dafa/phpup",
  "installed_at": "2026-08-29T12:00:00",
  "package_manager": "apt",
  "brew_prefix": "",
  "port_prefix": "",
  "architecture": "x86_64",
  "os": "Debian 13",
  "php_min_series": "8.2",
  "apache_version": "2.4.71",
  "mariadb_version": "13.1.2",
  "php_version": "8.6.0",
  "phpmyadmin_version": "5.2.3",
  "mariadb_port": "mariadb-13.1",
  "php_port": "php86"
}
```

Notable keys:

- **`package_manager`** — `apt` on Debian/Ubuntu, `pacman` on Arch/Omarchy (or `brew`/`port` on macOS).
- **`php_min_series`** — the minimum PHP series `fu` will offer (default `8.2`). Lower it (e.g. to `7.4`) to enable installing EOL series for legacy codebases. Override per-run with `PHPPUP_PHP_MIN_SERIES=7.4 ./phpup.sh` (env wins over config — handy for CI/testing). On Arch, `fu` lists the official `php` and `php-legacy` slots rather than arbitrary series.
- **`mariadb_port` / `php_port`** — the MacPorts series/port chosen at install; detection reads these instead of sniffing the filesystem.
- **`install_path`** — informational on Linux/macOS (the stack location is derived from the script); on Windows this is the real install root.

**Legacy migration:** configs from before v1.2.0 lived at `~/.config/phpup/config.json` — they're moved automatically to the stack folder on first run. The old location is removed; no manual step needed.

## After Installation

| Question                    | Answer                                 |
| --------------------------- | -------------------------------------- |
| Where to put website files? | `~/phpup/www`                          |
| Test your PHP setup?        | http://localhost/phpinfo.php           |
| Access phpMyAdmin?          | http://localhost/phpmyadmin            |
| Login to phpMyAdmin?        | Username: `root` / Password: _(blank)_ |
| PHP from terminal?          | `php` in PATH (apt via `update-alternatives`; pacman `/usr/bin/php`, or `/usr/local/bin/php` for the selected `php-legacy` slot) |

## Changing the website directory

Press **W** in the dashboard, or use the CLI verb against an installed stack:

```bash
phpup website-root
phpup website-root --path "$HOME/Projects/My Site/public"
phpup website-root --path "$HOME/phpup/www"
```

The first command prints the current directory; `--path` accepts an existing absolute directory. phpup validates the change with Apache's config test, reloads Apache if it is running, and restores the previous configuration if the test fails. Your files stay where they are. `status --json` reports the configured root in `paths.www` and sets `urls.phpinfo` to `null` for a custom root.

## Listing projects (`apps`)

`phpup apps --json` lists the project folders under the active website root for a launcher. A folder is listed when it has `index.php`, `index.html` or `index.htm` at its top level, or `public/index.php`, `public/index.html` or `public/index.htm`. When a root `.htaccess` routes the project root to `public/` (Trongate's catch-all, or a `^$ public/` rule), the launch address stays the project root, and `entry` reports `index.htm` when that is the entry point. An assets-only rewrite rule does not change the launch address. The payload and exit codes are in [`docs/CLI.md`](CLI.md) §16.

## Omarchy bar menu

On Omarchy, [`integrations/omarchy/phpup.stack`](../integrations/omarchy/README.md) adds a bar widget with Apache, PHP-FPM and MariaDB status, a start and stop row for each service, **Web root** (a folder picker that applies the change through phpup's validation), **Apps** (a launcher for the projects `phpup apps` finds) and the dashboard's terminal actions. Install it from a checkout with the steps in [`integrations/omarchy/README.md`](../integrations/omarchy/README.md). It reads `phpup status --json --fast` and expects `phpup.sh` at `~/phpup/phpup.sh` unless `scriptPath` is set.

## WSL2

Works out of the box on Ubuntu and Debian under WSL2. The script:

- Auto-configures Apache directory permissions for the home directory (`chmod o+x $HOME`)
- Adds the `<Directory>` grant required when DocumentRoot is outside `/var/www`
- Uses the same apt packages as native Linux

Arch Linux under WSL2 uses the pacman backend instead, with systemd enabled in `/etc/wsl.conf`.

**Finding your website:** Visit `http://localhost` in your Windows browser. WSL2 forwards `localhost` automatically.

## ARM (Raspberry Pi, ARM64 servers)

Both the ondrej/php and MariaDB.org repositories provide `arm64` packages for Debian/Ubuntu. phpup detects the architecture via `uname -m` (display only — apt selects the correct architecture automatically from the same repo URLs). Arch's official repositories are x86_64; Arch Linux ARM is a separate port and the pacman backend is untested there.

ARM testing is ongoing — feedback welcome.

## Troubleshooting

**Apache returns 403 Forbidden:**
The home directory may not be world-executable. Run: `chmod o+x $HOME`

**phpMyAdmin login fails with "Access denied for user 'phpmyadmin'":**
The `dbconfig-common` package may have written credentials without creating the user. The latest phpup creates the control user explicitly — re-run the install (press **I**).

**MariaDB fails to start after delete + reinstall:**
The data directory may have stale files. phpup purges `/var/lib/mysql` on delete and re-initialises on install. If you manually deleted without phpup, run:
```bash
sudo rm -rf /var/lib/mysql/*
mariadb-install-db --user=mysql --datadir=/var/lib/mysql
sudo systemctl start mariadb
```

**PHP version shown in dashboard doesn't match `phpinfo()`:**
The dashboard re-detects the live stack on every render, so both rows should agree (Web Stack = CLI version, Service Status = FPM version). If they differ, a Homebrew/getphp php may be shadowing `/usr/bin/php` on PATH — phpup resolves the apt-managed binary via `update-alternatives` so this can't happen, but `brew shellenv` in `~/.bashrc` can confuse other tools. On Arch, detection ignores Omarchy's `mise` shim (it checks pacman ownership with `pacman -Qo`) and `manage_path` warns if the shim still shadows `/usr/bin/php`. Run `fu` again to re-sync.

**PHP-FPM won't stop via `systemctl stop php*-fpm`:**
systemd's glob does not match FPM unit names reliably — it can silently leave `php8.5-fpm` running. phpup stops each installed FPM version by explicit unit name. For manual stops use the explicit name: `sudo systemctl stop php8.5-fpm` (apt) or `php-fpm` / `php-fpm-legacy` (Arch).

**phpMyAdmin warns "The $cfg['TempDir'] ... is not accessible":**
On Debian, the `php-fpm` systemd unit ships `ProtectSystem=full`, which makes `/usr` read-only to the FPM process — so `/usr/share/phpmyadmin/tmp` can never be written no matter the permissions. phpup uses `/var/lib/phpmyadmin/tmp` (outside the read-only mount) instead. On Arch, phpup writes systemd drop-ins setting `ProtectHome=off` and `ReadWritePaths` for `~/phpup` and `/var/lib/phpmyadmin/tmp`.

**phpMyAdmin warns about a missing cookie encryption key:**
The `$cfg['blowfish_secret']` was missing. Re-run the install (press **I**) or configure — phpup writes a stable secret to `/etc/phpmyadmin/conf.d/phpup.php` so PMA cookies survive restarts.

**"command not found: curl" on first run:**
The Quick Start command already handles this, installing curl with `apt` or `pacman` depending on the system. If you downloaded the script directly, install curl first with the same package manager.

## Support

Open an [issue](https://github.com/DaFa66/phpup/issues) or submit a [pull request](https://github.com/DaFa66/phpup/pulls).
