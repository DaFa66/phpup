#!/usr/bin/env bash
# tests/harness-pacman.sh
# Ad-hoc verification for phpup.sh's Arch Linux + Omarchy (pacman) backend:
# package detection, PHP slot & FPM wiring (php + php-legacy), outdated summary,
# Omarchy-aware sysupgrade, systemd hardening drop-ins, and switch boot hooks.
#
# Extracts the REAL function bodies from phpup.sh and stubs only pacman,
# systemctl, and sudo. Touches nothing on the machine.
#
# Run:  bash tests/harness-pacman.sh

set -u
cd "$(dirname "$0")/.." || exit 1
bash -n phpup.sh || { echo "ABORT: phpup.sh has a syntax error"; exit 1; }

PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1 (got [$2] expected [$3])"; FAIL=$((FAIL+1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "$2" "$3"; fi; }

PY=python3; command -v python3 >/dev/null 2>&1 || PY=python
extract_fn() {
    "$PY" - "$1" <<'PYEOF'
import sys
name = sys.argv[1]
src = open('phpup.sh').read().split('\n')
start = None
for i, line in enumerate(src):
    if line.startswith(name + '() {'):
        start = i
        break
if start is None:
    sys.exit(2)
depth = 0
out = []
for line in src[start:]:
    depth += line.count('{') - line.count('}')
    out.append(line)
    if depth <= 0 and line.strip() == '}':
        break
print('\n'.join(out))
PYEOF
}

TMP=$(mktemp -d "${TMPDIR:-/tmp}/phpup-pacman-XXXXXX") || exit 1
trap 'rm -rf "$TMP"' EXIT

WANTED="pacman_pkg_version detect_apache detect_mariadb php_via_apache
fpm_socket fpm_unit_name apache_fpm_conf fpm_versions_installed
fpm_active_version pacman_fpm_display_version summarize_pacman_outdated
pacman_php_pkgs pacman_php_ready enable_php_extension_pacman
pacman_sysupgrade apache_proc_name service_names cmd_cli_service cmd_cli_lifecycle
switch_boot_state switch_disable_phpup_boot switch_restore_phpup_boot"

: > "$TMP/lib.sh"
for fn in $WANTED; do
    extract_fn "$fn" >> "$TMP/lib.sh" || { echo "ABORT: could not extract $fn"; exit 1; }
    printf '\n' >> "$TMP/lib.sh"
done
# shellcheck disable=SC1090
. "$TMP/lib.sh"

# Globals
USE_APT=0
USE_PACMAN=1
USE_PORTS=0
IS_OMARCHY=0
APACHE=0; APACHE_VERSION=""
MARIADB=0; MARIADB_VERSION=""
PHP=0; PHP_VERSION=""
SW_WARN=""

# ---- Stubs ---------------------------------------------------------------
FAKE_INSTALLED=""
FAKE_ENABLED=""
CALL_LOG=""

pacman() {
    case "$1" in
        -Q)
            shift
            local pkg line found
            for pkg in "$@"; do
                found=0
                while IFS= read -r line; do
                    if [[ "${line%% *}" == "$pkg" ]]; then
                        printf '%s\n' "$line"
                        found=1
                        break
                    fi
                done <<< "$FAKE_INSTALLED"
                [[ $found == 1 ]] || return 1
            done
            ;;
        *)
            CALL_LOG="${CALL_LOG}|pacman $*"
            return 0
            ;;
    esac
}

systemctl() {
    case "$1" in
        is-enabled)
            case " $FAKE_ENABLED " in
                *" $2 "*) echo "enabled"; return 0 ;;
                *) echo "disabled"; return 1 ;;
            esac
            ;;
        disable|enable)
            CALL_LOG="${CALL_LOG}|systemctl $*"
            return 0
            ;;
    esac
}

sudo() {
    CALL_LOG="${CALL_LOG}|sudo $*"
    "$@"
}

# ---- Package version parsing & component detection -----------------------
printf '\nPackage version parsing and component detection:\n'
FAKE_INSTALLED="apache 2.4.71-1
mariadb 1:13.1.2-1
php 8.5.13-1
php-fpm 8.5.13-1"

eq 'strips pkgrel from apache'  "$(pacman_pkg_version apache)"  '2.4.71'
eq 'strips epoch and pkgrel'    "$(pacman_pkg_version mariadb)" '13.1.2'
eq 'missing package is empty'   "$(pacman_pkg_version nope)"    ''

detect_apache
eq 'detect_apache sets APACHE=1'       "$APACHE"         '1'
eq 'detect_apache reads version'       "$APACHE_VERSION" '2.4.71'

detect_mariadb
eq 'detect_mariadb sets MARIADB=1'     "$MARIADB"         '1'
eq 'detect_mariadb reads mariadb'      "$MARIADB_VERSION" '13.1.2'

FAKE_INSTALLED="mariadb-lts 12.3.4-1"
detect_mariadb
eq 'detect_mariadb detects mariadb-lts' "$MARIADB_VERSION" '12.3.4'

FAKE_INSTALLED=""
detect_apache
detect_mariadb
eq 'absent apache sets APACHE=0'       "$APACHE"  '0'
eq 'absent mariadb sets MARIADB=0'     "$MARIADB" '0'

# ---- PHP-FPM paths, slots, and display labels ----------------------------
printf '\nPHP-FPM slots, sockets, units, and Apache wiring:\n'
if php_via_apache; then bad 'pacman uses PHP-FPM, not mod_php' yes no; else ok 'pacman uses PHP-FPM, not mod_php'; fi
eq 'default FPM socket'          "$(fpm_socket php)"        '/run/php-fpm/php-fpm.sock'
eq 'legacy FPM socket'           "$(fpm_socket php-legacy)" '/run/php-fpm-legacy/php-fpm.sock'
eq 'default FPM unit'            "$(fpm_unit_name php)"        'php-fpm'
eq 'legacy FPM unit'             "$(fpm_unit_name php-legacy)" 'php-fpm-legacy'
eq 'Apache FPM drop-in conf'     "$(apache_fpm_conf)"          '/etc/httpd/conf/conf.d/phpup-php-fpm.conf'
eq 'Apache process name is httpd' "$(apache_proc_name)"        'httpd'
eq 'Service names are httpd + mariadb' "$(service_names)"      'httpd mariadb'

FAKE_INSTALLED="php-fpm 8.5.13-1
php-legacy-fpm 8.3.37-1"
eq 'fpm_versions_installed lists both slots' \
   "$(fpm_versions_installed | tr '\n' ' ' | sed 's/ $//')" 'php php-legacy'
eq 'display label for current slot' "$(pacman_fpm_display_version php)"        '8.5'
eq 'display label for legacy slot'  "$(pacman_fpm_display_version php-legacy)" '8.3 legacy'

# Override apache_fpm_conf to a temp file to test fpm_active_version
FAKE_CONF="$TMP/phpup-php-fpm.conf"
apache_fpm_conf() { echo "$FAKE_CONF"; }

printf 'SetHandler "proxy:unix:/run/php-fpm-legacy/php-fpm.sock|fcgi://localhost"\n' > "$FAKE_CONF"
eq 'active FPM read from legacy conf' "$(fpm_active_version)" 'php-legacy'

printf 'SetHandler "proxy:unix:/run/php-fpm/php-fpm.sock|fcgi://localhost"\n' > "$FAKE_CONF"
eq 'active FPM read from current conf' "$(fpm_active_version)" 'php'

rm -f "$FAKE_CONF"
FAKE_ENABLED="php-fpm-legacy"
eq 'active FPM falls back to enabled systemd unit' "$(fpm_active_version)" 'php-legacy'

FAKE_ENABLED=""
eq 'active FPM falls back to installed slot' "$(fpm_active_version)" 'php'

# ---- Package lists per PHP slot ------------------------------------------
printf '\nPHP slot package lists:\n'
eq 'php slot packages'        "$(pacman_php_pkgs php)"        'php php-fpm php-gd php-sqlite php-sodium'
eq 'php-legacy slot packages' "$(pacman_php_pkgs php-legacy)" 'php-legacy php-legacy-fpm php-legacy-gd php-legacy-sqlite php-legacy-sodium'

for slot in php php-legacy; do
    FAKE_INSTALLED="$slot 8.5.13-1"
    if pacman_php_ready "$slot"; then bad "$slot CLI-only is incomplete" complete partial
    else ok "$slot CLI-only is incomplete"; fi
    FAKE_INSTALLED=$(pacman_php_pkgs "$slot" | tr ' ' '\n' | sed 's/$/ 8.5.13-1/')
    if pacman_php_ready "$slot"; then ok "$slot with FPM and extensions is complete"
    else bad "$slot with FPM and extensions is complete" partial complete; fi
done

# The Arch configuration path uses GNU sed.
if sed --version >/dev/null 2>&1; then
    ini="$TMP/php.ini"
    printf ';   extension=mysqli\n;extension=mysqli\n;extension=mysqlnd\n' > "$ini"
    enable_php_extension_pacman "$ini" mysqli
    enable_php_extension_pacman "$ini" mysqli
    eq 'enables mysqli once and preserves the example' "$(cat "$ini")"         $';   extension=mysqli\nextension=mysqli\n;extension=mysqlnd'
    printf 'extension=mysqli\nextension = "mysqli.so"\n' > "$ini"
    enable_php_extension_pacman "$ini" mysqli
    eq 'repairs previously duplicated active entries' "$(cat "$ini")" 'extension=mysqli'
fi

printf '\nphpMyAdmin tarball validation:\n'
(
    # bash 3.2 (macOS) reads nothing from `source <(...)`: use a real file.
    pma_fn=$(mktemp)
    sed -n '/^install_pma_tarball() (/,/^)/p' phpup.sh > "$pma_fn"
    source "$pma_fn"
    rm -f "$pma_fn"
    print_info() { :; }
    print_err() { :; }
    curl() { cp "$archive" "${@: -1}"; }

    archive="$TMP/broken.tar.gz"
    printf invalid > "$archive"
    mkdir "$TMP/pma"
    printf previous > "$TMP/pma/index.php"
    if install_pma_tarball 1 "$TMP/pma" 2>/dev/null; then exit 1; fi
    if install_pma_tarball 1 "$TMP/missing-pma" 2>/dev/null; then exit 1; fi
    [[ $(cat "$TMP/pma/index.php") == previous && ! -e "$TMP/missing-pma" ]] || exit 1

    mkdir -p "$TMP/archive/phpMyAdmin-1-all-languages"
    printf replacement > "$TMP/archive/phpMyAdmin-1-all-languages/index.php"
    tar -czf "$archive" -C "$TMP/archive" phpMyAdmin-1-all-languages || exit 1
    install_pma_tarball 1 "$TMP/pma" || exit 1
    [[ $(cat "$TMP/pma/index.php") == replacement &&
        $(cat "$TMP/pma/phpup-version.txt") == 1 && ! -e "$TMP/pma.phpup-stage" ]]
)
eq 'rejects invalid archives and replaces a validated installation' "$?" 0

# ---- Outdated package summary --------------------------------------------
printf '\nOutdated package grouping (checkupdates / pacman -Qu):\n'
RAW_UPDATES="apache 2.4.70-1 -> 2.4.71-1
mariadb 13.1.1-1 -> 13.1.2-1
mariadb-clients 13.1.1-1 -> 13.1.2-1
php 8.5.12-1 -> 8.5.13-1
php-fpm 8.5.12-1 -> 8.5.13-1
php-gd 8.5.12-1 -> 8.5.13-1
php-legacy 8.3.36-1 -> 8.3.37-1
unrelated-pkg 1.0-1 -> 1.1-1"

SUMMARY=$(summarize_pacman_outdated "$RAW_UPDATES")
EXPECTED_SUMMARY="apache|2.4.70|2.4.71|1
mariadb|13.1.1|13.1.2|2
php|8.5.12|8.5.13|3
php-legacy|8.3.36|8.3.37|1"
eq 'groups stack families and ignores unrelated packages' "$SUMMARY" "$EXPECTED_SUMMARY"

# ---- Omarchy vs plain Arch sysupgrade ------------------------------------
printf '\nFull system upgrade routing (Arch vs Omarchy):\n'
CALL_LOG=""
IS_OMARCHY=0
pacman_sysupgrade
eq 'plain Arch runs sudo pacman -Syu --noconfirm' \
   "$CALL_LOG" '|sudo pacman -Syu --noconfirm|pacman -Syu --noconfirm'

omarchy-update-pacman() { CALL_LOG="${CALL_LOG}|omarchy-update-pacman $*"; return 0; }
CALL_LOG=""
IS_OMARCHY=1
pacman_sysupgrade
eq 'Omarchy delegates to omarchy-update-pacman -Syu --noconfirm' \
   "$CALL_LOG" '|omarchy-update-pacman -Syu --noconfirm'

# ---- Switch handover boot hooks ------------------------------------------
printf '\nStack switch boot state hooks (httpd + mariadb):\n'
FAKE_ENABLED="httpd mariadb"
eq 'switch_boot_state reads httpd' "$(switch_boot_state httpd)" 'enabled'

CALL_LOG=""; SW_WARN=""
switch_disable_phpup_boot
case "$CALL_LOG" in
    *"systemctl disable httpd"*|*"systemctl disable mariadb"*)
        ok 'switch_disable_phpup_boot disables httpd (not apache2)' ;;
    *)
        bad 'switch_disable_phpup_boot disables httpd (not apache2)' "$CALL_LOG" 'systemctl disable httpd' ;;
esac
case "$SW_WARN" in
    *"httpd mariadb is still enabled"*)
        ok 'warns when httpd/mariadb remain enabled after disable' ;;
    *)
        bad 'warns when httpd/mariadb remain enabled after disable' "$SW_WARN" 'httpd mariadb is still enabled' ;;
esac

CALL_LOG=""
switch_restore_phpup_boot enabled enabled
case "$CALL_LOG" in
    *"systemctl enable httpd"*"systemctl enable mariadb"*)
        ok 'switch_restore_phpup_boot re-enables httpd and mariadb' ;;
    *)
        bad 'switch_restore_phpup_boot re-enables httpd and mariadb' "$CALL_LOG" 'systemctl enable httpd ... mariadb' ;;
esac

# ---- Source contracts (Arch + Omarchy hardening and safety) --------------
printf '\nSource contracts (Arch + Omarchy safety & systemd hardening):\n'
check_src() {
    if grep -qF -- "$2" <<<"$3"; then ok "$1"; else bad "$1" "missing" "$2"; fi
}
SRC=$(cat phpup.sh)
check_src 'httpd.service drop-in disables ProtectHome'       'ProtectHome=off' "$SRC"
check_src 'php-fpm drop-in grants ReadWritePaths'            'ReadWritePaths=%s /var/lib/phpmyadmin/tmp' "$SRC"
check_src 'mariadb initialized via mariadb-install-db'       'mariadb-install-db --user=mysql --basedir=/usr --datadir=' "$SRC"
check_src 'Apache FPM drop-in sets ProxyTimeout 300'         'ProxyTimeout 300' "$SRC"
check_src 'detect_php guards against Omarchy mise shims'     'pacman -Qo "$managed_bin"' "$SRC"
check_src 'manage_path warns if mise shim shadows php'       '/mise/shims/' "$SRC"
check_src 'no partial pacman -Sy upgrades anywhere'          'pacman -S --needed --noconfirm' "$SRC"
if grep -qE 'pacman -Sy[^u]' phpup.sh; then
    bad 'must never run partial pacman -Sy <pkg>' 'found pacman -Sy' 'none'
else
    ok 'never runs partial pacman -Sy <pkg>'
fi

printf '\nIndividual service control:\n'
print_ok() { :; }
print_err() { :; }
tcp_port_listening() { [[ $PORT_BUSY == "$1" ]]; }
port_owner_active() { return 1; }
systemctl() {
    case "$1" in
        show) printf '%s\n' "$LOAD_STATE" ;;
        start|stop) CALL_LOG="${CALL_LOG}|systemctl $*" ;;
    esac
}
PORT_BUSY=""
LOAD_STATE=loaded
printf 'SetHandler "proxy:unix:/run/php-fpm-legacy/php-fpm.sock|fcgi://localhost"\n' > "$FAKE_CONF"
CALL_LOG=""
cmd_cli_service stop php
eq 'stops only the active legacy FPM unit' "$CALL_LOG" \
    '|sudo systemctl stop php-fpm-legacy.service|systemctl stop php-fpm-legacy.service'
CALL_LOG=""
cmd_cli_service start mariadb
eq 'starts MariaDB independently' "$CALL_LOG" \
    '|sudo systemctl start mariadb.service|systemctl start mariadb.service'
CALL_LOG=""
PORT_BUSY=80
cmd_cli_service start apache
eq 'reports a conflicting Apache port' "$?" 5
eq 'does not start Apache on a conflicting port' "$CALL_LOG" ''
LOAD_STATE=not-found
cmd_cli_service stop apache
eq 'reports an unavailable service' "$?" 3
eq 'does not stop an unavailable service' "$CALL_LOG" ''

printf '\nWhole-stack service control:\n'
detect_all() { STACK=1; }
svc_running_flag() {
    case "$1" in
        apache) echo "$apache_running" ;;
        mariadb) echo "$mariadb_running" ;;
        php) echo "$php_running" ;;
    esac
}
start_services() { php_running=1; }
stop_services() { php_running=0; }
CLI_JSON=0 CLI_QUIET=1 PORT_BUSY=""
apache_running=1 mariadb_running=1 php_running=0
cmd_cli_lifecycle start
eq 'starts FPM when Apache and MariaDB are already running' "$php_running:$CLI_EXIT" '1:0'
apache_running=0 mariadb_running=0 php_running=1
cmd_cli_lifecycle stop
eq 'stops FPM when it is the only service running' "$php_running:$CLI_EXIT" '0:0'
start_services() { return 1; }
apache_running=1 mariadb_running=1 php_running=0
cmd_cli_lifecycle start
eq 'reports a failed FPM start' "$CLI_EXIT" 1

printf '\nRESULT: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
