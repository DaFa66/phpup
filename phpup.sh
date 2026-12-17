#!/usr/bin/env bash
# ============================================================
#  phpup — Mac & Linux Web Stack Installer & Dashboard
#  Inspired by getphp.org (Mac, Linux)
#  GitHub: https://github.com/DaFa66/phpup
#  Author: Simon Field (aka - DaFa)
#  License: MIT
#  Date: 2026-12-15
#  Version: 1.4.0
# ============================================================

# ---- Config -------------------------------------------------
REMOTE_URL='https://raw.githubusercontent.com/DaFa66/phpup/HEAD/phpup.sh'
# Runtime version (the script is usually streamed, so no file to grep).
PHPUP_VERSION="1.4.0"
BASE_DIR="${HOME}/phpup"
DEFAULT_DOC_ROOT="${BASE_DIR}/www"
DOC_ROOT="$DEFAULT_DOC_ROOT"
LOGS_DIR="${BASE_DIR}/logs"
# PHP session store: kept inside the stack, out of the system temp directory
# that every PHP process on the host shares.
SESSIONS_DIR="${BASE_DIR}/sessions"
CONFIG_DIR="${BASE_DIR}"
CONFIG_FILE="${BASE_DIR}/config.json"
LEGACY_CONFIG_DIR="${HOME}/.config/phpup"
PHP_MIN_SERIES="8.2"    # fu download floor; overridable via config.json
DATA_BACKUP_DIR="${BASE_DIR}/data_backup"
# Set by detect_backend when an Intel Mac keeps the Homebrew backend: brew has
# retired Intel, ships no bottles there, and so compiles PHP from source.
INTEL_BREW_NO_BOTTLES=0

# ---- Colour Constants ---------------------------------------
ESC='\033'
RED="${ESC}[31m"
GREEN="${ESC}[32m"
YELLOW="${ESC}[33m"
BLUE="${ESC}[34m"
CYAN="${ESC}[36m"
BOLD="${ESC}[1m"
UNDERLINE="${ESC}[4m"
RESET="${ESC}[0m"

# ---- Platform Detection -------------------------------------
ARCH=$(uname -m)
OS_TYPE="${OSTYPE}"

if [[ "${OS_TYPE}" == "darwin"* ]]; then
    OS_NAME="macOS"
    OS_DISTRO="macOS"
    OS_VERSION=$(sw_vers -productVersion 2>/dev/null || echo "unknown")
    OS_MAJOR=$(echo "$OS_VERSION" | cut -d. -f1)
    SHELL_PROFILE="${HOME}/.zshrc"
    HTTPD_USER="_www"
    USE_APT=0
    USE_PACMAN=0
    IS_OMARCHY=0
elif [[ "${OS_TYPE}" == "linux-gnu"* ]]; then
    OS_NAME="Linux"
    OS_ID=""
    OS_ID_LIKE=""
    IS_OMARCHY=0
    if [[ -f /etc/os-release ]]; then
        OS_ID=$(grep '^ID=' /etc/os-release | head -1 | cut -d= -f2 | tr -d '"' | tr '[:upper:]' '[:lower:]')
        OS_ID_LIKE=$(grep '^ID_LIKE=' /etc/os-release | head -1 | cut -d= -f2 | tr -d '"' | tr '[:upper:]' '[:lower:]')
    fi
    if [[ "$OS_ID" == "omarchy" || -x /usr/share/omarchy/bin/omarchy ]]; then
        IS_OMARCHY=1
    fi
    if [[ $IS_OMARCHY == 0 ]] && command -v lsb_release &>/dev/null; then
        OS_VERSION=$(lsb_release -rs 2>/dev/null || echo "unknown")
        OS_DISTRO=$(lsb_release -is 2>/dev/null || echo "Linux")
    elif [[ -f /etc/os-release ]]; then
        # lsb_release not installed on minimal Debian / Arch / Omarchy — parse os-release instead
        OS_DISTRO=$(grep '^ID=' /etc/os-release | head -1 | cut -d= -f2 | tr -d '"' | sed 's/.*/\u&/')
        OS_VERSION=$(grep '^VERSION_ID=' /etc/os-release | head -1 | cut -d= -f2 | tr -d '"')
        [[ -z "$OS_DISTRO" ]] && OS_DISTRO="Linux"
        if [[ -z "$OS_VERSION" ]]; then
            if [[ "$OS_ID" == "arch" || "$OS_ID_LIKE" == *"arch"* ]]; then
                OS_VERSION="rolling"
            else
                OS_VERSION="unknown"
            fi
        fi
    else
        OS_VERSION="unknown"
        OS_DISTRO="Linux"
    fi
    SHELL_PROFILE="${HOME}/.bashrc"
    if command -v pacman &>/dev/null && { ! command -v apt-get &>/dev/null || [[ "$OS_ID" == "arch" || "$OS_ID" == "omarchy" || "$OS_ID_LIKE" == *"arch"* ]]; }; then
        HTTPD_USER="http"
        USE_APT=0
        USE_PACMAN=1
    else
        HTTPD_USER="www-data"
        USE_APT=1
        USE_PACMAN=0
    fi
else
    OS_NAME="Unknown"
    OS_DISTRO="Unknown"
    OS_VERSION="unknown"
    SHELL_PROFILE="${HOME}/.bashrc"
    HTTPD_USER="www-data"
    USE_APT=0
    USE_PACMAN=0
    IS_OMARCHY=0
fi

# ---- Homebrew Detection -------------------------------------
HOMEBREW=0
BREW_PREFIX=""
# Skip the probe on Linux: apt/pacman is the backend there, brew is irrelevant, and
# `brew --version` measured ~420ms per invocation in WSL — paid by the
# dashboard and by every CLI poll.
if [[ $USE_APT == 0 && $USE_PACMAN == 0 ]] && brew --version &>/dev/null; then
    HOMEBREW=1
    BREW_PREFIX=$(brew --prefix)
fi

# ---- MacPorts Detection -------------------------------------
USE_PORTS=0            # 1 = MacPorts backend active (Intel macOS only)
MACPORTS=0             # 1 = /opt/local/bin/port present on machine
PORT_PREFIX="/opt/local"
MACPORTS_PATHS_FILE="/etc/paths.d/macports"   # new-login-shell PATH entry (self-healed by manage_path)
MARIADB_PORT="mariadb-12.3"   # fallback candidate: mariadb-11.4
PHP_PORT="php85"               # active PHP port (changes on fu switch)
PMA_DIR="/opt/local/share/phpmyadmin"   # ports backend tarball target
MACPORTS_VERSION="2.12.5"      # bump when a new MacPorts release ships (see install.php)
MACPORTS_MIN_OS="10.15"        # below this: machine not viable for a modern stack

# ---- MacPorts paths (single source of truth) ----------------
PORTS_APACHE_CONF="${PORT_PREFIX}/etc/apache2/httpd.conf"
PORTS_APACHE_MODDIR="${PORT_PREFIX}/lib/apache2/modules"
PORTS_APACHE_DOCROOT="${PORT_PREFIX}/www/apache2/html"
PORTS_APACHECTL="${PORT_PREFIX}/sbin/apachectl"
# MacPorts paths are derived from $MARIADB_PORT at each use, never cached at
# load time: the series can change mid-run (config load, series sniff, or a
# cross-series update), and a stale cached datadir path silently points the
# wrong server at the wrong data.

if [[ -x "${PORT_PREFIX}/bin/port" ]]; then
    MACPORTS=1
fi

APACHE=0
MARIADB=0
PHP=0
PHPMYADMIN=0
STACK=0

# ---- JSON Helpers (no jq dependency) ------------------------
json_get() {
    # Usage: json_get "$json_string" "key"
    # Extremely naive JSON parser — sufficient for our flat config
    local json="$1" key="$2"
    echo "$json" | grep -o "\"${key}\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" | head -1 | sed 's/.*: *"\([^"]*\)".*/\1/'
}

# ---- Config Persistence -------------------------------------
migrate_config() {
    # Pre-1.2.0 installs wrote config to ~/.config/phpup; co-locate it
    # with the stack so the config travels with the install folder.
    if [[ -f "$LEGACY_CONFIG_DIR/config.json" && ! -f "$CONFIG_FILE" ]]; then
        cp "$LEGACY_CONFIG_DIR/config.json" "$CONFIG_FILE"
        rm -rf "$LEGACY_CONFIG_DIR"
        print_ok "Migrated phpup config to $CONFIG_FILE"
    fi
}

load_config() {
    # Read config.json into globals. Missing/corrupt config falls back
    # to defaults — never blocks startup. Precedence for php_min_series:
    # PHPPUP_PHP_MIN_SERIES env > config.json > built-in default.
    local json
    if [[ -f "$CONFIG_FILE" ]]; then
        json=$(cat "$CONFIG_FILE")
    else
        return 0
    fi

    # shellcheck disable=SC2155
    local min_series mariadb_port php_port
    min_series=$(json_get "$json" "php_min_series")
    mariadb_port=$(json_get "$json" "mariadb_port")
    php_port=$(json_get "$json" "php_port")

    if [[ -n "${PHPPUP_PHP_MIN_SERIES:-}" ]]; then
        PHP_MIN_SERIES="$PHPPUP_PHP_MIN_SERIES"
    elif [[ -n "$min_series" ]]; then
        PHP_MIN_SERIES="$min_series"
    fi
    [[ -n "$mariadb_port" ]] && MARIADB_PORT="$mariadb_port"
    [[ -n "$php_port" ]] && PHP_PORT="$php_port"
}

# One value out of config.json. save_config() writes a fixed shape, so a
# targeted match is enough and phpup stays free of a JSON parser dependency.
config_value() {
    local key="$1" file="${CONFIG_FILE:-}"
    [[ -n "$file" && -f "$file" ]] || return 1
    sed -n "s/^[[:space:]]*\"${key}\"[[:space:]]*:[[:space:]]*\"\{0,1\}\([^\",]*\)\"\{0,1\},\{0,1\}[[:space:]]*$/\1/p" "$file" | head -1
}

save_config() {
    local install_path="$1"
    local apache_ver="$2"
    local mariadb_ver="$3"
    local php_ver="$4"
    local phpmyadmin_ver="$5"

    mkdir -p "$CONFIG_DIR"

    local now
    now=$(date "+%Y-%m-%dT%H:%M:%S")

    local pkg_mgr="brew"
    [[ $USE_APT == 1 ]] && pkg_mgr="apt"
    [[ ${USE_PACMAN:-0} == 1 ]] && pkg_mgr="pacman"
    [[ $USE_PORTS == 1 ]] && pkg_mgr="port"

    cat > "$CONFIG_FILE" << EOF
{
  "install_path": "${install_path}",
  "installed_at": "${now}",
  "package_manager": "${pkg_mgr}",
  "brew_prefix": "${BREW_PREFIX}",
  "port_prefix": "${PORT_PREFIX}",
  "architecture": "${ARCH}",
  "os": "${OS_DISTRO} ${OS_VERSION}",
  "php_min_series": "${PHP_MIN_SERIES}",
  "apache_version": "${apache_ver}",
  "mariadb_version": "${mariadb_ver}",
  "php_version": "${php_ver}",
  "phpmyadmin_version": "${phpmyadmin_ver}",
  "mariadb_port": "${MARIADB_PORT}",
  "php_port": "${PHP_PORT}"
}
EOF
}

clear_config() {
    if [[ -f "$CONFIG_FILE" ]]; then
        rm -f "$CONFIG_FILE"
    fi
    if [[ -d "$LEGACY_CONFIG_DIR" ]]; then
        rm -rf "$LEGACY_CONFIG_DIR"
    fi
}

# ---- Component Detection ------------------------------------
pacman_pkg_version() {
    # Upstream version of an installed pacman package (strip epoch and pkgrel)
    pacman -Q "$1" 2>/dev/null | awk '{print $2}' | sed 's/^[0-9]*://; s/-.*//'
}

detect_apache() {
    if [[ $USE_APT == 1 ]]; then
        # ^ii = installed. rc (removed, config kept) must NOT count as installed —
        # otherwise delete leaves rc packages and reinstall skips them.
        if dpkg -l apache2 2>/dev/null | grep -q '^ii'; then
            APACHE=1
            APACHE_VERSION=$(dpkg -s apache2 2>/dev/null | grep '^Version:' | awk '{print $2}' | cut -d- -f1)
        else
            APACHE=0
            APACHE_VERSION=""
        fi
    elif [[ ${USE_PACMAN:-0} == 1 ]]; then
        if pacman -Q apache &>/dev/null; then
            APACHE=1
            APACHE_VERSION=$(pacman_pkg_version apache)
        else
            APACHE=0
            APACHE_VERSION=""
        fi
    elif [[ $USE_PORTS == 1 ]]; then
        if [[ -f "${PORT_PREFIX}/etc/apache2/httpd.conf" ]]; then
            APACHE=1
            APACHE_VERSION=$("${PORT_PREFIX}/sbin/httpd" -v 2>/dev/null | sed -n 's/.*Apache\/\([0-9.]*\).*/\1/p')
        else
            APACHE=0
            APACHE_VERSION=""
        fi
    elif [[ -d "${BREW_PREFIX}/Cellar/httpd" ]]; then
        APACHE=1
        APACHE_VERSION=$(find "${BREW_PREFIX}/Cellar/httpd" -maxdepth 1 -mindepth 1 -exec basename {} \; 2>/dev/null | sort -V | tail -1)
    else
        APACHE=0
        APACHE_VERSION=""
    fi
}

detect_mariadb() {
    if [[ $USE_APT == 1 ]]; then
        if dpkg -l mariadb-server 2>/dev/null | grep -q '^ii'; then
            MARIADB=1
            MARIADB_VERSION=$(dpkg -s mariadb-server 2>/dev/null | grep '^Version:' | awk '{print $2}' | cut -d- -f1 | cut -d: -f2 | sed 's/+maria~.*//')
        else
            MARIADB=0
            MARIADB_VERSION=""
        fi
    elif [[ ${USE_PACMAN:-0} == 1 ]]; then
        if pacman -Q mariadb &>/dev/null; then
            MARIADB=1
            MARIADB_VERSION=$(pacman_pkg_version mariadb)
        elif pacman -Q mariadb-lts &>/dev/null; then
            MARIADB=1
            MARIADB_VERSION=$(pacman_pkg_version mariadb-lts)
        else
            MARIADB=0
            MARIADB_VERSION=""
        fi
    elif [[ $USE_PORTS == 1 ]]; then
        # MARIADB_PORT comes from config.json (persisted at install/switch);
        # this sniff is a last-resort migration shim for configs written
        # before ports were persisted (pre-1.1.0). If the configured series
        # datadir is absent but any other mariadb-<series> datadir exists,
        # adopt the newest of them so the stack still resolves. Match every
        # series: pinning the glob to 10–12 hid 13.x entirely.
        if [[ ! -d "${PORT_PREFIX}/var/db/${MARIADB_PORT}" ]]; then
            local found_series
            found_series=$(find "${PORT_PREFIX}/var/db" -maxdepth 1 -type d -name 'mariadb-[0-9]*.*' 2>/dev/null | sed 's@.*/@@' | sort -V | tail -1)
            [[ -n "$found_series" ]] && MARIADB_PORT="$found_series"
        fi
        if [[ -d "${PORT_PREFIX}/var/db/${MARIADB_PORT}" ]]; then
            MARIADB=1
            # MacPorts installs the client at the versioned path (no
            # /opt/local/bin/mariadb symlink) and prints "from X.Y.Z-MariaDB"
            # (not "Distrib X.Y.Z" like brew). Try the versioned client first,
            # fall back to the generic path, then extract any dotted version.
            local maria_client="${PORT_PREFIX}/lib/${MARIADB_PORT}/bin/mariadb"
            MARIADB_VERSION=$("$maria_client" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
            [[ -z "$MARIADB_VERSION" ]] && \
                MARIADB_VERSION=$("${PORT_PREFIX}/bin/mariadb" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
        else
            MARIADB=0
            MARIADB_VERSION=""
        fi
    elif [[ -d "${BREW_PREFIX}/Cellar/mariadb" ]]; then
        MARIADB=1
        MARIADB_VERSION=$(find "${BREW_PREFIX}/Cellar/mariadb" -maxdepth 1 -mindepth 1 -exec basename {} \; 2>/dev/null | sort -V | tail -1)
    else
        MARIADB=0
        MARIADB_VERSION=""
    fi
}

brew_services() {
    # `brew services` as the INVOKING user. Homebrew refuses to run as root, and the
    # switch may legitimately be invoked through sudo for the port and stop work — so
    # drop back to SUDO_USER instead of failing. Every caller used to discard stderr,
    # which is why the only symptom was "services did not start".
    # The binary is resolved absolutely: after `sudo -u user -H env -u SUDO_*` the PATH
    # is the invoking shell's, which is not guaranteed to hold brew under cron or a
    # sudoers secure_path.
    local brew_bin="brew"
    [[ -x "${BREW_PREFIX:-}/bin/brew" ]] && brew_bin="${BREW_PREFIX}/bin/brew"
    if [[ $EUID -eq 0 ]]; then
        if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
            # Scrub the SUDO_* markers: brew services reads them and puts the job in
            # the user/ domain instead of the gui/ one it uses for a normal user.
            sudo -u "$SUDO_USER" -H env -u SUDO_USER -u SUDO_UID -u SUDO_GID \
                -u SUDO_COMMAND "$brew_bin" services "$@"
            return $?
        fi
        print_warn "brew services needs a normal user — skipping: brew services $*"
        return 1
    fi
    "$brew_bin" services "$@"
}

# Resolve the ACTIVE Homebrew PHP formula from the linked binary:
# meta 'php' (Cellar/php) or a versioned one (Cellar/php@X.Y after a fu
# switch). Falls back to 'php' when nothing is linked.
brew_active_php() {
    local php_link
    php_link=$(readlink "${BREW_PREFIX}/bin/php" 2>/dev/null || true)
    if [[ "$php_link" == *"/php@"* ]]; then
        printf 'php@%s' "$(printf '%s' "$php_link" | sed -n 's|.*/php@\([0-9.]*\)/.*|\1|p')"
    else
        printf 'php'
    fi
}

# The keg whose Apache module httpd.conf ACTUALLY loads — i.e. the PHP that
# serves requests. Read from the LoadModule line rather than assumed: the
# module can point at the meta 'php' formula while the CLI link points at a
# versioned php@X.Y, and then only the module describes what Apache really
# runs. Prints the keg prefix (e.g. /usr/local/opt/php); fails when unwired.
brew_serving_php_keg() {
    local conf="${BREW_PREFIX}/etc/httpd/httpd.conf"
    [[ -f "$conf" ]] || return 1
    local mod_path
    mod_path=$(grep -E '^[[:space:]]*LoadModule[[:space:]]+php_module[[:space:]]+' "$conf" 2>/dev/null | tail -1 | awk '{print $3}')
    [[ -n "$mod_path" ]] || return 1
    # Trim back from the module directory to the keg prefix
    [[ "$mod_path" == *"/lib/httpd/modules/"* ]] || return 1
    printf '%s' "${mod_path%%/lib/httpd/modules/*}"
}

# Switchable PHP formulae on Homebrew, oldest line first. Brew keeps its NEWEST
# line as the un-suffixed meta formula ('php', also accepted as php@X.Y) while
# the php@X.Y formulae are the pinned OLDER lines — so a menu built from php@X.Y
# alone silently omits the newest PHP available, the one most users want. Lines
# come from brew's own metadata rather than `brew search`, which lists the
# newest line's alias inconsistently between invocations. The newest line is
# printed as 'php' (its canonical name, which is what brew install/link expect).
brew_php_lines() {
    local lines newest l
    lines=$(brew info --json=v2 php 2>/dev/null | grep -o '"php@[0-9][0-9.]*"' | tr -d '"' | sort -V -u)
    if [[ -z "$lines" ]]; then
        # No metadata (offline, or the php formula is gone) — the meta formula
        # is still the newest line, so offer at least that.
        printf 'php\n'
        return
    fi
    newest=$(printf '%s\n' "$lines" | tail -1)
    while read -r l; do
        [[ -z "$l" ]] && continue
        if [[ "$l" == "$newest" ]]; then
            printf 'php\n'
        else
            printf '%s\n' "$l"
        fi
    done <<< "$lines"
}

# The newest PHP line in its versioned alias form, e.g. 'php@8.5'. The meta
# 'php' formula IS that line (php@X.Y for the same X.Y is an alias for it), and
# the alias form is what the fu menu shows, so the list reads as versions and a
# typed '8.5' selects the newest line.
brew_newest_php_alias() {
    local line
    line=$(brew_stable_version php)
    [[ -z "$line" ]] && line=$("${BREW_PREFIX}/opt/php/bin/php" -r 'echo PHP_VERSION;' 2>/dev/null)
    [[ -z "$line" ]] && return 1
    printf 'php@%s' "${line%.*}"
}

# Brew's advertised stable version for a formula, e.g. 8.5.12. Brew pretty-prints
# its JSON ("stable": "8.5.12"); the loose pattern also survives a compact blob,
# so a caller that re-serialises the metadata cannot silently break the parse.
brew_stable_version() {
    brew info --json=v2 "${1:-php}" 2>/dev/null \
        | sed -n 's/.*"stable": *"\([0-9][0-9.]*\)".*/\1/p' | head -1
}

# Aligned "<formula>  <installed> -> <available>" lines for the update prompt.
# Brew's plain output is names only, which says something changed but not what;
# the verbose form is "<name> (<old>) < <new>", or "!= <new>" when only the
# revision moved (a bottle rebuild of the same version).
brew_outdated_lines() {
    local raw line re
    raw=$(brew outdated --formula --verbose "$@" 2>/dev/null)
    [[ -z "$raw" ]] && return 0
    re='^([^ ]+) \(([^)]+)\) [<>!=]+ (.*)$'
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        if [[ "$line" =~ $re ]]; then
            printf '  %-12s %s -> %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}"
        else
            printf '  %s\n' "$line"
        fi
    done <<< "$raw"
}

APT_PHP_BIN_CACHE=""
PACMAN_PHP_BIN_CACHE=""

apt_php_bin() {
    # The system PHP binary phpup manages on apt (update-alternatives).
    # Resolves via the alternatives link so Homebrew/getphp shims on PATH
    # (brew shellenv in ~/.bashrc) can't shadow it. Memoized: the link only
    # changes at the two update-alternatives sites, which clear the cache.
    if [[ -n "$APT_PHP_BIN_CACHE" && -x "$APT_PHP_BIN_CACHE" ]]; then
        echo "$APT_PHP_BIN_CACHE"
        return
    fi
    local bin
    bin=$(readlink -f /etc/alternatives/php 2>/dev/null || true)
    if [[ -z "$bin" || ! -x "$bin" ]]; then
        bin=$(command -v php 2>/dev/null || true)
    fi
    if [[ -n "$bin" && -x "$bin" ]]; then
        APT_PHP_BIN_CACHE="$bin"
        echo "$bin"
    fi
}

pacman_php_slot() {
    # Active PHP package slot on Arch/Omarchy: "php" (current) or "php-legacy".
    # Resolved from Apache's managed FPM conf, then our /usr/local/bin/php shim,
    # then an enabled FPM unit, then installed packages.
    local conf
    conf=$(apache_fpm_conf)
    if [[ -f "$conf" ]]; then
        if grep -q 'php-fpm-legacy/php-fpm\.sock' "$conf" 2>/dev/null; then
            echo "php-legacy"; return 0
        elif grep -q 'php-fpm/php-fpm\.sock' "$conf" 2>/dev/null; then
            echo "php"; return 0
        fi
    fi
    if [[ -L /usr/local/bin/php ]]; then
        local target
        target=$(readlink -f /usr/local/bin/php 2>/dev/null || true)
        case "$target" in
            */php-legacy) echo "php-legacy"; return 0 ;;
            */php)        echo "php"; return 0 ;;
        esac
    fi
    if systemctl is-enabled php-fpm 2>/dev/null | grep -q enabled; then
        echo "php"; return 0
    elif systemctl is-enabled php-fpm-legacy 2>/dev/null | grep -q enabled; then
        echo "php-legacy"; return 0
    fi
    if pacman -Q php &>/dev/null; then
        echo "php"; return 0
    elif pacman -Q php-legacy &>/dev/null; then
        echo "php-legacy"; return 0
    fi
    return 1
}

pacman_php_bin() {
    # The system PHP binary phpup manages on Arch/Omarchy. Never bare `php` from
    # PATH: Omarchy's mise shims (~/.local/share/mise/shims/php) sit ahead of
    # /usr/bin and would otherwise shadow or fake a pacman-managed PHP stack.
    if [[ -n "$PACMAN_PHP_BIN_CACHE" && -x "$PACMAN_PHP_BIN_CACHE" ]]; then
        echo "$PACMAN_PHP_BIN_CACHE"
        return
    fi
    local slot bin=""
    slot=$(pacman_php_slot || true)
    case "$slot" in
        php-legacy) [[ -x /usr/bin/php-legacy ]] && bin="/usr/bin/php-legacy" ;;
        php)        [[ -x /usr/bin/php ]] && bin="/usr/bin/php" ;;
    esac
    if [[ -z "$bin" ]]; then
        if [[ -x /usr/bin/php ]] && pacman -Qo /usr/bin/php &>/dev/null; then
            bin="/usr/bin/php"
        elif [[ -x /usr/bin/php-legacy ]] && pacman -Qo /usr/bin/php-legacy &>/dev/null; then
            bin="/usr/bin/php-legacy"
        fi
    fi
    if [[ -n "$bin" && -x "$bin" ]]; then
        PACMAN_PHP_BIN_CACHE="$bin"
        echo "$bin"
    fi
}

pacman_set_cli_slot() {
    # Point /usr/local/bin/php (ahead of /usr/bin on Arch/Omarchy) when switching
    # to php-legacy; remove our override when switching back to the default `php`
    # package so pacman's /usr/bin/php is never modified directly.
    local slot="$1"
    if [[ "$slot" == "php-legacy" ]]; then
        sudo mkdir -p /usr/local/bin 2>/dev/null || true
        sudo ln -sfn /usr/bin/php-legacy /usr/local/bin/php
    else
        if [[ -L /usr/local/bin/php ]]; then
            local target
            target=$(readlink -f /usr/local/bin/php 2>/dev/null || true)
            if [[ "$target" == "/usr/bin/php-legacy" || "$target" == "/usr/bin/php" ]]; then
                sudo rm -f /usr/local/bin/php 2>/dev/null || true
            fi
        fi
    fi
    PACMAN_PHP_BIN_CACHE=""
}

# The PHP binary belonging to THIS stack — the one phpup configures, serves and
# reports. Never bare `php` from PATH: another stack earlier on PATH (MacPorts
# /opt/local/bin, getphp, a stale MAMP entry) answers for a stack phpup does not
# manage. Reading MacPorts' PHP_EXTENSION_DIR is what made configure_php "find"
# extension .so files that brew's PHP does not have, and enable them in brew's
# php.ini — where every php process then warned on startup, for good. Same bug
# class as the detect_php PATH fix in 1.2.6.
stack_php_bin() {
    if [[ $USE_APT == 1 ]]; then
        local b
        b=$(apt_php_bin 2>/dev/null || true)
        if [[ -n "$b" ]]; then
            printf '%s' "$b"
        else
            command -v php 2>/dev/null
        fi
    elif [[ ${USE_PACMAN:-0} == 1 ]]; then
        local b
        b=$(pacman_php_bin 2>/dev/null || true)
        if [[ -n "$b" ]]; then
            printf '%s' "$b"
        else
            command -v php 2>/dev/null
        fi
    elif [[ $USE_PORTS == 1 ]]; then
        printf '%s' "${PORT_PREFIX}/bin/php"
    else
        printf '%s' "${BREW_PREFIX}/opt/$(brew_active_php)/bin/php"
    fi
}

detect_php() {
    if [[ $USE_APT == 1 ]]; then
        # Only a dpkg-owned binary counts as the stack's PHP. After a delete
        # the alternatives link is gone, and brew/getphp shims left on PATH
        # (brew shellenv in ~/.bashrc) would otherwise fake a partial stack.
        local managed_bin
        managed_bin=$(apt_php_bin 2>/dev/null || true)
        if [[ -n "$managed_bin" ]] && dpkg -S "$managed_bin" >/dev/null 2>&1; then
            PHP=1
            # Report the active version from the managed binary (versioned
            # installs have no php meta package)
            PHP_VERSION=$("$managed_bin" -r 'echo PHP_VERSION;' 2>/dev/null || dpkg -s php 2>/dev/null | grep '^Version:' | awk '{print $2}' | cut -d- -f1 | cut -d: -f2)
        else
            PHP=0
            PHP_VERSION=""
        fi
    elif [[ ${USE_PACMAN:-0} == 1 ]]; then
        # Only a pacman-owned binary counts as the stack's PHP — Omarchy's mise
        # PHP shims on PATH must not fake an installed or partial stack.
        local managed_bin slot
        managed_bin=$(pacman_php_bin 2>/dev/null || true)
        if [[ -n "$managed_bin" ]] && pacman -Qo "$managed_bin" >/dev/null 2>&1; then
            PHP=1
            slot=$(pacman_php_slot || echo "php")
            PHP_VERSION=$("$managed_bin" -r 'echo PHP_VERSION;' 2>/dev/null || pacman_pkg_version "$slot")
        else
            PHP=0
            PHP_VERSION=""
        fi
    elif [[ $USE_PORTS == 1 ]]; then
        if [[ -x "${PORT_PREFIX}/bin/php" ]]; then
            PHP=1
            PHP_VERSION=$("${PORT_PREFIX}/bin/php" -r 'echo PHP_VERSION;' 2>/dev/null)
        else
            PHP=0
            PHP_VERSION=""
        fi
    elif [[ -d "${BREW_PREFIX}/Cellar/php" ]] || compgen -G "${BREW_PREFIX}/Cellar/php@*" >/dev/null 2>&1; then
        PHP=1
        # Report the PHP that Apache ACTUALLY loads — that is the version
        # serving requests, and the one phpinfo shows. Read it from the
        # LoadModule path in httpd.conf, not from the CLI link: the two can
        # point at different kegs (module on the meta 'php', link on a
        # versioned php@X.Y), and then only the module describes reality.
        # Never bare `php` from PATH — another stack earlier on PATH (MacPorts
        # /opt/local/bin, getphp, a stale MAMP/XAMPP entry) would report THAT
        # stack's version. Same bug class as the apt/update-alternatives fix
        # in 1.1.0.
        local _php_f _php_keg _php_bin
        _php_keg=$(brew_serving_php_keg 2>/dev/null || true)
        _php_bin=""
        if [[ -n "$_php_keg" && -x "${_php_keg}/bin/php" ]]; then
            _php_bin="${_php_keg}/bin/php"
        else
            # No module wired yet (fresh install) — use the active formula.
            _php_f=$(brew_active_php)
            _php_bin="${BREW_PREFIX}/opt/${_php_f}/bin/php"
        fi
        PHP_VERSION=$("$_php_bin" -r 'echo PHP_VERSION;' 2>/dev/null)
        if [[ -z "$PHP_VERSION" ]]; then
            # Formula path not runnable — bare php is better than nothing.
            PHP_VERSION=$(php -n -r 'echo PHP_VERSION;' 2>/dev/null)
        fi
        if [[ -z "$PHP_VERSION" ]]; then
            # Still nothing — fall back to the highest installed version
            # across the meta formula and any php@X.Y kegs.
            local best_ver=""
            for d in "${BREW_PREFIX}/Cellar/php" "${BREW_PREFIX}"/Cellar/php@*; do
                [[ -d "$d" ]] || continue
                local v
                v=$(find "$d" -maxdepth 1 -mindepth 1 -exec basename {} \; 2>/dev/null | sort -V | tail -1)
                if [[ -n "$v" && "$v" > "$best_ver" ]]; then
                    best_ver="$v"
                fi
            done
            PHP_VERSION="$best_ver"
        fi
    else
        PHP=0
        PHP_VERSION=""
    fi
}

detect_phpmyadmin() {
    if [[ $USE_APT == 1 ]]; then
        # Check tarball install first (phpup-version.txt written by install_pma_tarball)
        if [[ -f /usr/share/phpmyadmin/phpup-version.txt ]]; then
            PHPMYADMIN=1
            PHPMYADMIN_VERSION=$(cat /usr/share/phpmyadmin/phpup-version.txt)
        elif dpkg -l phpmyadmin 2>/dev/null | grep -q '^ii'; then
            PHPMYADMIN=1
            PHPMYADMIN_VERSION=$(dpkg -s phpmyadmin 2>/dev/null | grep '^Version:' | awk '{print $2}' | cut -d- -f1 | cut -d: -f2)
        else
            PHPMYADMIN=0
            PHPMYADMIN_VERSION=""
        fi
    elif [[ ${USE_PACMAN:-0} == 1 ]]; then
        local dir
        dir=$(pma_path)
        PHPMYADMIN=0
        PHPMYADMIN_VERSION=""
        if [[ -f "$dir/index.php" && -f "$dir/phpup-version.txt" ]]; then
            PHPMYADMIN_VERSION=$(cat "$dir/phpup-version.txt")
            PHPMYADMIN=1
        elif [[ "$dir" == /usr/share/webapps/phpMyAdmin && -f "$dir/index.php" ]] &&
            pacman -Q phpmyadmin &>/dev/null; then
            PHPMYADMIN_VERSION=$(pacman_pkg_version phpmyadmin)
            PHPMYADMIN=1
        fi
    elif [[ $USE_PORTS == 1 ]]; then
        if [[ -f "${PMA_DIR}/phpup-version.txt" ]]; then
            PHPMYADMIN=1
            PHPMYADMIN_VERSION=$(cat "${PMA_DIR}/phpup-version.txt")
        else
            PHPMYADMIN=0
            PHPMYADMIN_VERSION=""
        fi
    elif [[ -d "${BREW_PREFIX}/Cellar/phpmyadmin" ]]; then
        PHPMYADMIN=1
        PHPMYADMIN_VERSION=$(find "${BREW_PREFIX}/Cellar/phpmyadmin" -maxdepth 1 -mindepth 1 -exec basename {} \; 2>/dev/null | sort -V | tail -1)
    else
        PHPMYADMIN=0
        PHPMYADMIN_VERSION=""
    fi
}

is_service_running() {
    local svc="$1"
    if [[ $USE_APT == 1 ]]; then
        case "$svc" in
            apache|httpd)
                systemctl is-active --quiet apache2 2>/dev/null && return 0 || return 1
                ;;
            mariadb)
                systemctl is-active --quiet mariadb 2>/dev/null && return 0 || return 1
                ;;
            php)
                # FPM units don't reliably match the php*-fpm glob (verified:
                # systemd returns no match), so check the ACTIVE version explicitly
                local _fpm
                _fpm=$(fpm_active_version || true)
                [[ -n "$_fpm" ]] && systemctl is-active --quiet "php${_fpm}-fpm" 2>/dev/null && return 0 || return 1
                ;;
            *) return 1 ;;
        esac
    elif [[ ${USE_PACMAN:-0} == 1 ]]; then
        case "$svc" in
            apache|httpd)
                systemctl is-active --quiet httpd 2>/dev/null && return 0 || return 1
                ;;
            mariadb)
                systemctl is-active --quiet mariadb 2>/dev/null && return 0 || return 1
                ;;
            php)
                local _fpm _unit
                _fpm=$(fpm_active_version || true)
                [[ -n "$_fpm" ]] || return 1
                _unit=$(fpm_unit_name "$_fpm")
                systemctl is-active --quiet "$_unit" 2>/dev/null && return 0 || return 1
                ;;
            *) return 1 ;;
        esac
    else
        # Every check is pinned to the ACTIVE backend's executable path via
        # stack_proc(), so a coexisting stack's httpd/mysqld is never mistaken
        # for ours. Bare `pgrep -x httpd` matched ANY stack's process: on a
        # dual-stack Mac the dashboard reported the neighbouring brew stack as
        # this stack's services, and the S toggle then took the stop branch
        # forever (it could never reach the start path).
        case "$svc" in
            apache|httpd)
                stack_proc -x "httpd" && return 0 || return 1
                ;;
            mariadb)
                # MacPorts runs the server as "mysqld" (no mariadbd binary name);
                # brew/apt use "mariadbd". Match either so detection works on all
                # three backends.
                { stack_proc -x "mariadbd" || stack_proc -x "mysqld"; } && return 0 || return 1
                ;;
            php)
                if php_via_apache; then
                    # mod_php inside Apache — no standalone PHP-FPM service
                    is_service_running apache && return 0 || return 1
                fi
                stack_proc -f "(^|/)php-fpm" && return 0 || return 1
                ;;
            *) return 1 ;;
        esac
    fi
}

# Whether PHP is served INSIDE Apache (mod_php) rather than by a standalone
# PHP-FPM service. macOS uses mod_php on BOTH backends — brew loads libphp.so
# via httpd.conf, ports uses phpXX-apache2handler — while apt/Linux runs
# PHP-FPM. Detected from Apache's own config, so a stack genuinely wired to
# proxy_fcgi is still treated as FPM.
php_via_apache() {
    [[ $USE_APT == 1 || ${USE_PACMAN:-0} == 1 ]] && return 1
    [[ $USE_PORTS == 1 ]] && return 0
    local conf="${BREW_PREFIX}/etc/httpd/httpd.conf"
    [[ -f "$conf" ]] || return 1
    grep -qE "^[[:space:]]*LoadModule[[:space:]]+php[0-9]*_module" "$conf" 2>/dev/null
}

# ---- PHP-FPM Helpers (Linux: apt & pacman) ------------------
fpm_socket() {
    if [[ ${USE_PACMAN:-0} == 1 ]]; then
        if [[ "$1" == "php-legacy" ]]; then
            echo "/run/php-fpm-legacy/php-fpm.sock"
        else
            echo "/run/php-fpm/php-fpm.sock"
        fi
    else
        echo "/run/php/php${1}-fpm.sock"
    fi
}

fpm_unit_name() {
    if [[ ${USE_PACMAN:-0} == 1 ]]; then
        if [[ "$1" == "php-legacy" ]]; then
            echo "php-fpm-legacy"
        else
            echo "php-fpm"
        fi
    else
        echo "php${1}-fpm"
    fi
}

apache_fpm_conf() {
    if [[ ${USE_PACMAN:-0} == 1 ]]; then
        echo "/etc/httpd/conf/conf.d/phpup-php-fpm.conf"
    else
        echo "/etc/apache2/conf-available/phpup-php-fpm.conf"
    fi
}

fpm_versions_installed() {
    if [[ ${USE_PACMAN:-0} == 1 ]]; then
        # Installed Arch PHP-FPM slots: "php" (current) and/or "php-legacy"
        pacman -Q php-fpm &>/dev/null && echo "php"
        pacman -Q php-legacy-fpm &>/dev/null && echo "php-legacy"
        return 0
    fi
    # Installed PHP-FPM versions, e.g. "8.4 8.5" (excludes the php-fpm meta)
    dpkg -l 'php*-fpm' 2>/dev/null | awk '/^ii/{print $2}' | grep -E '^php[0-9]' | sed 's/^php\([0-9.]*\)-fpm$/\1/' | sort -V
}

fpm_active_version() {
    # The FPM version/slot phpup currently wires into Apache: the managed conf is
    # the source of truth, then an enabled FPM service, then the highest installed.
    local conf ver
    conf=$(apache_fpm_conf)
    if [[ ${USE_PACMAN:-0} == 1 ]]; then
        if [[ -f "$conf" ]]; then
            if grep -q 'php-fpm-legacy/php-fpm\.sock' "$conf" 2>/dev/null; then
                echo "php-legacy"; return 0
            elif grep -q 'php-fpm/php-fpm\.sock' "$conf" 2>/dev/null; then
                echo "php"; return 0
            fi
        fi
        local slot
        for slot in $(fpm_versions_installed); do
            if systemctl is-enabled "$(fpm_unit_name "$slot")" 2>/dev/null | grep -q enabled; then
                echo "$slot"; return 0
            fi
        done
        for slot in $(fpm_versions_installed); do
            echo "$slot"; return 0
        done
        return 1
    fi
    if [[ -f "$conf" ]]; then
        ver=$(grep -oP 'php\K[0-9.]+(?=-fpm\.sock)' "$conf" 2>/dev/null | head -1)
        [[ -n "$ver" ]] && { echo "$ver"; return 0; }
    fi
    local v
    for v in $(fpm_versions_installed | sort -Vr); do
        if systemctl is-enabled "php${v}-fpm" 2>/dev/null | grep -q enabled; then
            echo "$v"; return 0
        fi
    done
    return 1
}

pacman_fpm_display_version() {
    # Human-friendly version label for an Arch PHP-FPM slot (e.g. "8.5" or "8.3 legacy")
    local slot="$1" ver=""
    if [[ "$slot" == "php-legacy" ]]; then
        ver=$(pacman_pkg_version php-legacy-fpm)
        [[ -z "$ver" ]] && ver=$(pacman_pkg_version php-legacy)
        [[ -n "$ver" ]] && printf '%s legacy' "${ver%.*}" || printf 'php-legacy'
    else
        ver=$(pacman_pkg_version php-fpm)
        [[ -z "$ver" ]] && ver=$(pacman_pkg_version php)
        [[ -n "$ver" ]] && printf '%s' "${ver%.*}" || printf 'php'
    fi
}

write_systemd_dropin() {
    # Write a phpup-managed systemd drop-in for $1 (unit name without .service).
    # Arch/Omarchy units ship ProtectHome=on/true, which blocks serving ~/phpup/www
    # and writing logs/sessions inside ~/phpup.
    local unit="$1" body="$2"
    local dir="/etc/systemd/system/${unit}.service.d"
    sudo mkdir -p "$dir" 2>/dev/null || true
    printf '%s\n' "$body" | sudo tee "${dir}/phpup.conf" > /dev/null
    sudo systemctl daemon-reload 2>/dev/null || true
}

write_apache_fpm_conf() {
    # Regenerate the phpup-managed Apache PHP-FPM config for $1. Idempotent:
    # full rewrite each time; the first run keeps a .phpup.bak of the original.
    local version="$1" conf sock
    conf=$(apache_fpm_conf)
    sock=$(fpm_socket "$version")
    sudo mkdir -p "$(dirname "$conf")" 2>/dev/null || true
    [[ -f "$conf" && ! -f "${conf}.phpup.bak" ]] && sudo cp "$conf" "${conf}.phpup.bak"
    if [[ ${USE_PACMAN:-0} == 1 ]]; then
        sudo tee "$conf" > /dev/null <<EOF
# phpup — PHP-FPM integration (managed; regenerated on version switch)
ProxyTimeout 300
<FilesMatch "\.php$">
    SetHandler "proxy:unix:${sock}|fcgi://localhost"
</FilesMatch>
<Proxy "fcgi://localhost/">
    Require all granted
</Proxy>
EOF
    else
        sudo tee "$conf" > /dev/null <<EOF
# phpup — PHP-FPM integration (managed; regenerated on version switch)
<FilesMatch "\.php$">
    SetHandler "proxy:unix:${sock}|fcgi://localhost"
</FilesMatch>
<Proxy "fcgi://localhost/">
    Require all granted
</Proxy>
EOF
        sudo a2enconf phpup-php-fpm 2>/dev/null || true
    fi
}

enable_apache_fpm_modules() {
    # proxy + proxy_fcgi + setenvif — the modules FastCGI proxying needs
    if [[ ${USE_PACMAN:-0} == 1 ]]; then
        local conf="/etc/httpd/conf/httpd.conf"
        [[ -f "$conf" ]] || return 0
        sudo sed -i \
            -e 's|^#LoadModule proxy_module modules/mod_proxy.so|LoadModule proxy_module modules/mod_proxy.so|' \
            -e 's|^#LoadModule proxy_fcgi_module modules/mod_proxy_fcgi.so|LoadModule proxy_fcgi_module modules/mod_proxy_fcgi.so|' \
            -e 's|^#LoadModule setenvif_module modules/mod_setenvif.so|LoadModule setenvif_module modules/mod_setenvif.so|' \
            "$conf"
        return 0
    fi
    local mod
    for mod in proxy proxy_fcgi setenvif; do
        sudo a2enmod "$mod" 2>/dev/null || true
    done
}

disable_mod_php() {
    # Disable any enabled mod_php module — FPM is the runtime now
    if [[ ${USE_PACMAN:-0} == 1 ]]; then
        local conf="/etc/httpd/conf/httpd.conf"
        if [[ -f "$conf" ]] && grep -qE '^[[:space:]]*LoadModule[[:space:]]+php[0-9]*_module' "$conf" 2>/dev/null; then
            sudo sed -i -E 's|^([[:space:]]*LoadModule[[:space:]]+php[0-9]*_module)|#\1|' "$conf"
            print_ok "Disabled Apache mod_php in httpd.conf"
        fi
        return 0
    fi
    local mod
    mod=$(a2query -m 2>/dev/null | awk '{print $1}' | grep '^php' | head -1)
    if [[ -n "$mod" ]]; then
        sudo a2dismod "$mod" 2>/dev/null || true
        print_ok "Disabled Apache PHP module ($mod)"
    fi
}

# Wire Apache to proxy .php to the active FPM socket: write the phpup-managed
# conf, ensure FastCGI modules, disable mod_php. The caller reloads Apache
# (reload semantics differ per context).
wire_apache_fpm() {
    local version="$1"
    write_apache_fpm_conf "$version"
    enable_apache_fpm_modules
    disable_mod_php
}

# Enable + start the given FPM version/slot; disable + stop every other installed one.
set_fpm_active() {
    local version="$1" installed="$2" v unit
    for v in $installed; do
        unit=$(fpm_unit_name "$v")
        if [[ "$v" == "$version" ]]; then
            sudo systemctl enable "$unit" 2>/dev/null || true
            sudo systemctl restart "$unit" 2>/dev/null || true
        else
            sudo systemctl disable "$unit" 2>/dev/null || true
            sudo systemctl stop "$unit" 2>/dev/null || true
        fi
    done
}

switch_fpm_apt() {
    # Switch the Apache PHP-FPM runtime to $1, with rollback: on failure the
    # previous FPM version + Apache conf are restored.
    local target="$1"
    local prev conf conf_backup installed
    prev=$(fpm_active_version || true)
    conf=$(apache_fpm_conf)
    installed=$(fpm_versions_installed)
    [[ -f "$conf" ]] && conf_backup=$(cat "$conf")

    set_fpm_active "$target" "$installed"

    wire_apache_fpm "$target"
    sudo systemctl reload apache2 2>/dev/null || sudo systemctl restart apache2 2>/dev/null || true

    # Verify the target FPM is actually up before declaring success
    if ! systemctl is-active --quiet "php${target}-fpm" 2>/dev/null; then
        print_err "php${target}-fpm failed to start"
        # Always restore a sane Apache conf — never leave it pointing at a dead socket
        if [[ -n "$conf_backup" ]]; then
            printf '%s\n' "$conf_backup" | sudo tee "$conf" > /dev/null
        else
            sudo rm -f "$conf" 2>/dev/null || true
        fi
        if [[ -n "$prev" ]]; then
            print_warn "Restoring previous PHP-FPM ${prev}..."
            set_fpm_active "$prev" "$installed"
            # CLI follows the FPM runtime — restore the previous alternative too
            sudo update-alternatives --set php "/usr/bin/php${prev}" 2>/dev/null || true
            APT_PHP_BIN_CACHE=""
        fi
        sudo systemctl reload apache2 2>/dev/null || true
        return 1
    fi
    return 0
}

switch_fpm_pacman() {
    # Switch the Apache PHP-FPM runtime on Arch/Omarchy to $1 ("php" or "php-legacy"),
    # with rollback: on failure the previous FPM slot, Apache conf, and CLI link are restored.
    local target="$1"
    local prev conf conf_backup installed target_unit
    prev=$(fpm_active_version || true)
    conf=$(apache_fpm_conf)
    installed=$(fpm_versions_installed)
    target_unit=$(fpm_unit_name "$target")
    [[ -f "$conf" ]] && conf_backup=$(cat "$conf")

    set_fpm_active "$target" "$installed"

    wire_apache_fpm "$target"
    sudo systemctl reload httpd 2>/dev/null || sudo systemctl restart httpd 2>/dev/null || true

    if ! systemctl is-active --quiet "$target_unit" 2>/dev/null; then
        print_err "${target_unit} failed to start"
        if [[ -n "$conf_backup" ]]; then
            printf '%s\n' "$conf_backup" | sudo tee "$conf" > /dev/null
        else
            sudo rm -f "$conf" 2>/dev/null || true
        fi
        if [[ -n "$prev" ]]; then
            print_warn "Restoring previous PHP-FPM (${prev})..."
            set_fpm_active "$prev" "$installed"
            pacman_set_cli_slot "$prev"
        fi
        sudo systemctl reload httpd 2>/dev/null || true
        return 1
    fi
    return 0
}

verify_apache_php() {
    if [[ $DOC_ROOT != "$DEFAULT_DOC_ROOT" ]]; then
        printf 'skipped for custom website root\n'
        return 0
    fi
    # Version string Apache actually serves through PHP-FPM (phpinfo probe)
    local probe="${DOC_ROOT}/phpinfo.php"
    if [[ ! -f "$probe" ]]; then
        printf "<?php echo PHP_VERSION; ?>\n" | sudo tee "$probe" > /dev/null
    fi
    curl -s --max-time 5 "http://localhost/phpinfo.php" 2>/dev/null | grep -oP '\d+\.\d+\.\d+' | head -1
}

verify_php_tls() {
    # A PHP that cannot verify certificates breaks STARTTLS mail relays and every
    # HTTPS API call, and it fails quietly: the request just returns false. Ask
    # for a tiny resource and report whether the handshake verified. Prints "ok"
    # on success and nothing when the check fails.
    local php_bin out
    php_bin="$(stack_php_bin 2>/dev/null)" || return 1
    [[ -n "$php_bin" && -x "$php_bin" ]] || return 1
    out="$("$php_bin" -r '$c = stream_context_create(["http" => ["timeout" => 6]]); echo @file_get_contents("https://cloudflare.com/cdn-cgi/trace", false, $c) === false ? "" : "ok";' 2>/dev/null)"
    [[ "$out" == "ok" ]] && printf "ok"
}


# True if any process matching the pgrep args ($@) belongs to the ACTIVE
# backend. pgrep -x alone matches whichever stack owns the name (brew AND
# ports both run "httpd", and MacPorts' MariaDB daemon is "mysqld" while
# brew/apt run "mariadbd") — on a dual-stack machine that false-positives.
# The process command line includes the binary/config path, which pins it to
# one backend. brew php-fpm's master prints "php-fpm: master process
# (/usr/local/etc/php/8.4/php-fpm.conf)" — no binary path in argv[0], but the
# config path carries the prefix, so grep the whole command line.
stack_proc() {
    local prefix="$PORT_PREFIX"
    [[ $USE_PORTS == 1 ]] || prefix="$BREW_PREFIX"
    # Empty prefix (broken/absent brew with USE_PORTS=0) would match every
    # process — degenerate to the old false-positive. Treat as no-match.
    [[ -n "$prefix" ]] || return 1
    local pid
    for pid in $(pgrep "$@" 2>/dev/null); do
        ps -o command= -p "$pid" 2>/dev/null | grep -qF "$prefix" && return 0
    done
    return 1
}

stack_kill() {
    # Kill processes matching the pgrep patterns ($2..) that belong to the
    # ACTIVE backend (prefix-pinned via the same rule as stack_proc) — so
    # stopping one stack never takes down a coexisting stack's processes.
    # Usage: stack_kill <pgrep-flag> <pattern...>  (pgrep -x accepts only ONE
    # pattern, so run it once per pattern).
    local flag="$1"; shift
    local prefix="$PORT_PREFIX"
    [[ $USE_PORTS == 1 ]] || prefix="$BREW_PREFIX"
    local _pat _sp
    for _pat in "$@"; do
        for _sp in $(pgrep "$flag" "$_pat" 2>/dev/null); do
            ps -o command= -p "$_sp" 2>/dev/null | grep -qF "$prefix" && kill "$_sp" 2>/dev/null || true
        done
    done
}

detect_all() {
    STACK=0
    if [[ $USE_APT == 0 ]] && [[ ${USE_PACMAN:-0} == 0 ]] && [[ $HOMEBREW == 0 ]] && [[ $MACPORTS == 0 ]]; then
        return
    fi
    detect_apache
    detect_mariadb
    detect_php
    detect_phpmyadmin

    if [[ $APACHE == 1 && $MARIADB == 1 && $PHP == 1 && $PHPMYADMIN == 1 ]]; then
        if [[ ${USE_PACMAN:-0} == 1 ]]; then
            pacman_php_ready "$(pacman_php_slot || echo php)" || return 0
            local pma_conf="/etc/httpd/conf/conf.d/phpup-phpmyadmin.conf"
            if [[ ! -f "$pma_conf" ]] ||
                ! grep -Fxq "Alias /phpmyadmin \"$(pma_path)\"" "$pma_conf"; then
                return 0
            fi
        fi
        STACK=1
    fi
}

# ---- Utility Functions --------------------------------------
print_ok()    { printf "[${GREEN}  OK  ${RESET}] %s\n" "$1"; }
print_err()   { printf "[${RED} ERROR ${RESET}] %s\n" "$1"; }
print_warn()  { printf "[${YELLOW}  WAIT ${RESET}] %s\n" "$1"; }
print_note()  { printf "[${CYAN} NOTE ${RESET}] %s\n" "$1"; }

# The end of an update has three possible truths, and only one of them is
# "done": the stack came up with new components, the stack came up on the old
# ones, or the stack did not come up at all.
print_update_summary() {
    local stack_ok="$1" components_ok="$2"
    if [[ "$stack_ok" -eq 0 ]]; then
        print_warn "The stack did not come up — see the messages above."
    elif [[ "$components_ok" -eq 0 ]]; then
        print_warn "Update incomplete: the stack is running, but some components could not be upgraded (see above)."
    else
        print_ok "UPDATE COMPLETE!"
    fi
}

print_info()  { printf "${CYAN}%s${RESET}\n" "$1"; }

# 32-byte phpMyAdmin blowfish secret. PMA warns on missing AND on >32 bytes —
# token_hex(16) is exactly 32 chars = 32 bytes. Generated per-install; never a
# static known-default.
pma_secret() {
    python3 -c 'import secrets; print(secrets.token_hex(16))' 2>/dev/null \
        || head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n'
}

# Quiet apt update: suppress the "no stable CLI" warning apt emits when its
# output is piped (non-TTY), plus the "can be upgraded" notices. Real errors pass through.
apt_update_quiet() {
    sudo apt update -qq > /dev/null 2>&1 || true
}

# Collapse `apt list --upgradable` output into compact per-family summary lines.
# Raw apt lines look like:
#   php8.5-cli/trixie 8.5.10-1+0~20260828.25+debian13~1.gbpfea0b8 amd64 [upgradable from: 8.5.9-1+0~...]
# Emits "<family>|<old>|<new>|<count>" per family (php8.x / apache2 / mariadb-server),
# versions stripped of epoch + debian revision so only the upstream version shows.
summarize_apt_outdated() {
    printf '%s\n' "$1" | awk '
        {
            pkg = $1; sub(/\/.*/, "", pkg)
            new = $2; sub(/-.*/, "", new); sub(/^[0-9]+:/, "", new)
            old = $0; sub(/^.*\[upgradable from: /, "", old); sub(/\]$/, "", old)
            sub(/-.*/, "", old); sub(/^[0-9]+:/, "", old)
            if (pkg ~ /^php[0-9]+\.[0-9]+/)        { fam = pkg; sub(/-.*/, "", fam) }
            else if (pkg ~ /^libapache2-mod-php/)  { fam = "php-mod" }
            else if (pkg ~ /^apache2/)             { fam = "apache2" }
            else if (pkg ~ /^mariadb-server/)      { fam = "mariadb-server" }
            else                                    { next }
            if (!(fam in seen)) { seen[fam] = 1; order[++n] = fam; first_old[fam] = old; first_new[fam] = new }
            count[fam]++
        }
        END { for (i = 1; i <= n; i++) { f = order[i]; printf "%s|%s|%s|%d\n", f, first_old[f], first_new[f], count[f] } }
    '
}

# Collapse `checkupdates` / `pacman -Qu` output into compact per-family summary lines.
# Raw lines look like:
#   php 8.5.12-1 -> 8.5.13-1
#   php-fpm 8.5.12-1 -> 8.5.13-1
# Emits "<family>|<old>|<new>|<count>" per family (apache / mariadb / php / php-legacy / phpmyadmin),
# versions stripped of epoch + pkgrel so only the upstream version shows.
summarize_pacman_outdated() {
    printf '%s\n' "$1" | awk '
        {
            pkg = $1
            old = $2; sub(/-.*/, "", old); sub(/^[0-9]+:/, "", old)
            new = $4; sub(/-.*/, "", new); sub(/^[0-9]+:/, "", new)
            if (pkg == "apache")                   { fam = "apache" }
            else if (pkg ~ /^mariadb/)             { fam = "mariadb" }
            else if (pkg ~ /^php-legacy/)          { fam = "php-legacy" }
            else if (pkg ~ /^php(-|$)/)            { fam = "php" }
            else if (pkg == "phpmyadmin")          { fam = "phpmyadmin" }
            else                                   { next }
            if (!(fam in seen)) { seen[fam] = 1; order[++n] = fam; first_old[fam] = old; first_new[fam] = new }
            count[fam]++
        }
        END { for (i = 1; i <= n; i++) { f = order[i]; printf "%s|%s|%s|%d\n", f, first_old[f], first_new[f], count[f] } }
    '
}

# Full system upgrade on Arch/Omarchy (never run partial -Sy upgrades).
# On Omarchy, delegate to omarchy-update-pacman when present so a systemd
# upgrade runs in a PID 1 scope and cannot SIGKILL the transaction.
pacman_sysupgrade() {
    if [[ ${IS_OMARCHY:-0} == 1 ]] && command -v omarchy-update-pacman &>/dev/null; then
        omarchy-update-pacman -Syu --noconfirm "$@"
    else
        sudo pacman -Syu --noconfirm "$@"
    fi
}

# ---- Prerequisites Check ------------------------------------
check_prerequisites() {
    # Linux: pacman (Arch / Omarchy) prerequisites
    if [[ ${USE_PACMAN:-0} == 1 ]]; then
        local missing=() pkg
        for pkg in base-devel procps-ng file git curl; do
            if ! pacman -Q "$pkg" &>/dev/null; then
                missing+=("$pkg")
            fi
        done
        if [[ ${#missing[@]} -gt 0 ]]; then
            printf "\n"
            print_warn "Installing Arch/Omarchy prerequisites (${missing[*]})..."
            sudo pacman -S --needed --noconfirm "${missing[@]}"
            print_ok "Arch/Omarchy prerequisites installed"
        fi
    # Linux: apt prerequisites
    elif [[ "${OS_TYPE}" == "linux-gnu"* ]]; then
        local need_apt=0
        for pkg in build-essential procps file git curl; do
            if ! dpkg -s "$pkg" &>/dev/null; then
                need_apt=1
                break
            fi
        done
        if [[ $need_apt == 1 ]]; then
            printf "\n"
            print_warn "Installing Linux prerequisites (build-essential, procps, file, git, curl)..."
            apt_update_quiet && sudo apt install -y build-essential procps file git curl
            print_ok "Linux prerequisites installed"
        fi
    fi

    # macOS: Xcode CLT
    if [[ "${OS_TYPE}" == "darwin"* ]]; then
        if ! xcode-select -p &>/dev/null; then
            printf "\n"
            print_warn "Xcode Command Line Tools required. Starting installation..."
            xcode-select --install 2>/dev/null || true
            printf "\n"
            print_warn "Press Enter after the Xcode CLT installation completes..."
            # Recheck CLT in a loop — never proceed into source builds without it
            # (missing CLT wastes an hour of build time on older Macs).
            while ! xcode-select -p &>/dev/null; do
                print_warn "Xcode CLT is still not installed. Waiting for installation to finish..."
                print_warn "Press Enter once the Xcode CLT installation has completed..."
                read -r || return 1
            done
            print_ok "Xcode CLT detected."
        fi
        if [[ $USE_PORTS == 1 ]]; then
            print_info "MacPorts backend: packages compile from source — Xcode CLT is required."
            # CLT 16+ installer bug (MacPorts hotlist #clts16): updating an older
            # CLT leaves /usr/include/c++/v1 stripped to a __cxx_version marker —
            # clang then fails EVERY C++ compile ('new' file not found) even when
            # the SDK is intact. Detect BEFORE a ports source build burns 10-20
            # minutes. A healthy CLT has ~185 headers; <10 means damage.
            local clt_cpp="${DEVELOPER_DIR:-$(xcode-select -p)}/usr/include/c++/v1"
            if [[ -d "$clt_cpp" ]] && [[ "$(ls -A "$clt_cpp" 2>/dev/null | wc -l | tr -d ' ')" -lt 10 ]]; then
                print_warn "CLT C++ headers appear damaged (${clt_cpp} is near-empty)."
                print_warn "This breaks source C++ builds (e.g. MariaDB). Fix:"
                print_warn "  sudo rm -rf /Library/Developer/CommandLineTools/usr/include/c++"
                print_warn "  (MacPorts hotlist: https://trac.macports.org/wiki/ProblemHotlist#clts16)"
            fi
        fi
        # sudo timestamp dir world-writable (e.g. 702/733) makes sudo distrust
        # the cache and prompt on EVERY invocation — the "password spam" UX
        # (seen live 2026-08-13: 3-4 instant asks, no 5-min caching). One-line
        # fix; detection signature: writable but NOT readable (the broken modes
        # grant others write-only; a healthy 755 dir is readable).
        if [[ -d /var/db/sudo/ts ]] && [[ -w /var/db/sudo/ts ]] && [[ ! -r /var/db/sudo/ts ]]; then
            print_warn "sudo timestamp dir /var/db/sudo/ts is world-writable — sudo cannot cache credentials (prompts every time)."
            sudo chmod 755 /var/db/sudo /var/db/sudo/ts 2>/dev/null && print_ok "Fixed sudo ts dir permissions (755)" \
                || print_warn "Could not fix — run: sudo chmod 755 /var/db/sudo /var/db/sudo/ts"
        fi
    fi
}

check_brew_path() {
    # Ensure brew is in PATH (critical on Linux where it may not auto-configure)
    if [[ $HOMEBREW == 1 ]] && ! command -v brew &>/dev/null; then
        if [[ -f /home/linuxbrew/.linuxbrew/bin/brew ]]; then
            eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"
        elif [[ -f /usr/local/bin/brew ]]; then
            eval "$(/usr/local/bin/brew shellenv)"
        elif [[ -f /opt/homebrew/bin/brew ]]; then
            eval "$(/opt/homebrew/bin/brew shellenv)"
        fi
    fi
}

# ---- Install Homebrew ---------------------------------------
install_homebrew() {
    if [[ $HOMEBREW == 1 ]]; then
        return
    fi

    printf "\n"
    print_warn "Homebrew not found. Installing..."
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"

    # Post-install PATH setup
    if [[ "${OS_TYPE}" == "linux-gnu"* ]]; then
        if [[ -f /home/linuxbrew/.linuxbrew/bin/brew ]]; then
            eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"
            if ! grep -q 'linuxbrew/bin/brew shellenv' "$SHELL_PROFILE" 2>/dev/null; then
                echo 'eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"' >> "$SHELL_PROFILE"
            fi
            print_ok "Added Homebrew to PATH in ${SHELL_PROFILE}"
        fi
    fi

    if command -v brew &>/dev/null; then
        HOMEBREW=1
        BREW_PREFIX=$(brew --prefix)
        print_ok "Homebrew installed successfully"
    else
        print_err "Homebrew installation failed"
        exit 1
    fi
}

# ---- Install MacPorts ---------------------------------------
install_macports() {
    [[ $MACPORTS == 1 ]] && return
    printf "\n"
    print_warn "MacPorts not found. Installing MacPorts ${MACPORTS_VERSION}..."
    local osver token
    osver=$(sw_vers -productVersion)
    if [[ "${osver%%.*}" -ge 11 ]]; then
        # 11+ tokens are single-component (11, 12, ... 26) — drop the minor
        osver="${osver%%.*}"
    else
        # 10.x tokens are two-component (10.6 ... 10.15) — keep major.minor
        osver=$(echo "$osver" | cut -d. -f1-2)
    fi
    case "$osver" in
        10.6) token="10.6-SnowLeopard";; 10.7) token="10.7-Lion";;
        10.8) token="10.8-MountainLion";; 10.9) token="10.9-Mavericks";;
        10.10) token="10.10-Yosemite";;  10.11) token="10.11-ElCapitan";;
        10.12) token="10.12-Sierra";;    10.13) token="10.13-HighSierra";;
        10.14) token="10.14-Mojave";;    10.15) token="10.15-Catalina";;
        11) token="11-BigSur";; 12) token="12-Monterey";; 13) token="13-Ventura";;
        14) token="14-Sonoma";; 15) token="15-Sequoia";; 26) token="26-Tahoe";;
        *) print_err "No MacPorts installer for macOS ${osver} — this machine is not viable for a modern web stack."; return 1 ;;
    esac
    local ver="$MACPORTS_VERSION"
    local url="https://github.com/macports/macports-base/releases/download/v${ver}/MacPorts-${ver}-${token}.pkg"
    local pkg="/tmp/MacPorts-${ver}-${token}.pkg"
    if ! curl -fsSL --connect-timeout 30 "$url" -o "$pkg"; then
        print_err "Failed to download MacPorts installer: $url"
        return 1
    fi
    sudo installer -pkg "$pkg" -target / || { print_err "MacPorts installer failed"; return 1; }
    rm -f "$pkg"
    export PATH="${PORT_PREFIX}/bin:${PORT_PREFIX}/sbin:${PATH}"
    MACPORTS=1
    print_ok "MacPorts installed"
    print_info "Updating ports tree (first selfupdate can take a few minutes)..."
    sudo "${PORT_PREFIX}/bin/port" -v selfupdate || print_warn "port selfupdate failed — ports tree may be stale"
}

# ---- MacPorts: follow the ports tree --------------------------
# `port upgrade outdated` only upgrades INSTALLED ports, so a stack installed
# when php85/mariadb-12.3 were newest stayed on them forever — the port name
# changes with the series (php85 → php86, mariadb-12.3 → mariadb-13.1) and
# `upgrade` never crosses that. These helpers ask the tree what the newest
# series is so install and update can move to it (Simon, 2026-11-27).
ports_tree_ports() {
    # $1 = name regex. Prints matching port names, one per line.
    "${PORT_PREFIX}/bin/port" -q search --name --regex "$1" 2>/dev/null \
        | awk '{print $1}' | grep -E "$1" | sort -u
}

ports_installed_ports() {
    "${PORT_PREFIX}/bin/port" list 2>/dev/null | awk '{print $1}'
}

ports_latest_php() {
    # Highest phpNN in the tree (falls back to installed ports when the tree
    # cannot be read). Empty when neither knows anything.
    local names v best=""
    names=$(ports_tree_ports '^php[0-9]+$')
    [[ -z "$names" ]] && names=$(ports_installed_ports | grep -E '^php[0-9]+$')
    for v in $(printf '%s\n' "$names" | sed -n 's/^php\([0-9][0-9]\)$/\1/p'); do
        if [[ -z "$best" || "$(printf '%s\n%s\n' "$best" "$v" | sort -V | tail -1)" == "$v" ]]; then
            best="$v"
        fi
    done
    [[ -n "$best" ]] && printf 'php%s' "$best"
}

ports_latest_mariadb() {
    # MariaDB's own "Stable" series wins when it can be reached: the ports tree
    # also carries a release-candidate series (mariadb-13.2 while 13.2 is RC),
    # and moving a developer's data onto an RC is not what "latest" means.
    local names v best="" stable
    names=$(ports_tree_ports '^mariadb-[0-9]+\.[0-9]+$')
    [[ -z "$names" ]] && names=$(ports_installed_ports | grep -E '^mariadb-[0-9]+\.[0-9]+$')
    if command -v latest_mariadb_series >/dev/null 2>&1; then
        stable=$(latest_mariadb_series 2>/dev/null || true)
        if [[ -n "$stable" ]] && printf '%s\n' "$names" | grep -qx "mariadb-${stable}"; then
            printf 'mariadb-%s' "$stable"
            return 0
        fi
    fi
    for v in $(printf '%s\n' "$names" | sed -n 's/^mariadb-\([0-9][0-9]*\.[0-9][0-9]*\)$/\1/p'); do
        if [[ -z "$best" || "$(printf '%s\n%s\n' "$best" "$v" | sort -V | tail -1)" == "$v" ]]; then
            best="$v"
        fi
    done
    [[ -n "$best" ]] && printf 'mariadb-%s' "$best"
}

ports_series_of() {
    # 'php86' → 8.6, 'mariadb-13.1' → 13.1
    local n="$1"
    if [[ "$n" == php[0-9][0-9] ]]; then
        n="${n#php}"
        printf '%s.%s' "${n:0:1}" "${n:1}"
    elif [[ "$n" == mariadb-[0-9]* ]]; then
        printf '%s' "${n#mariadb-}"
    else
        printf '%s' "$n"
    fi
}

ports_is_newer() {
    # ports_is_newer <candidate> <current>: true when candidate is a newer series.
    local a b
    a=$(ports_series_of "$1"); b=$(ports_series_of "$2")
    [[ -z "$a" || -z "$b" ]] && return 1
    [[ "$a" == "$b" ]] && return 1
    [[ "$(printf '%s\n%s\n' "$b" "$a" | sort -V | tail -1)" == "$a" ]]
}

ports_move_php() {
    # Install a newer phpNN, select it, and leave PHP_PORT pointing at it.
    # The caller re-points Apache with configure_apache afterwards.
    local new_port="$1" current="$PHP_PORT"
    [[ -z "$new_port" || "$new_port" == "$current" ]] && return 0
    print_info "Installing ${new_port} (compiles from source on Intel — this can take a while)..."
    sudo -v || true
    if ! sudo "${PORT_PREFIX}/bin/port" -N install "$new_port" "${new_port}-apache2handler" \
            "${new_port}-mysql" "${new_port}-curl" "${new_port}-gd" "${new_port}-intl" \
            "${new_port}-mbstring" "${new_port}-sqlite" "${new_port}-openssl"; then
        print_err "${new_port} failed to install — PHP stays on ${current}"
        return 1
    fi
    sudo "${PORT_PREFIX}/bin/port" select --set php "$new_port" 2>/dev/null || true
    PHP_PORT="$new_port"
    print_ok "PHP now on ${new_port} (${current} left installed for fu)"
    return 0
}

ports_move_mariadb() {
    # Cross-series MariaDB move. Each series owns its own datadir, so the old
    # data is never touched: dump the user schemas, install the new series,
    # initialise its datadir, restore, switch. Any failure before the switch
    # leaves the old series installed and the old datadir intact.
    local new_port="$1" old_port="$MARIADB_PORT"
    [[ -z "$new_port" || "$new_port" == "$old_port" ]] && return 0

    local dump_dir dump_file=""
    dump_dir="${BASE_DIR}/dumps"
    mkdir -p "$dump_dir" 2>/dev/null || true

    # 1. Dump from the OLD series (start it briefly — stop_services ran already).
    sudo "${PORT_PREFIX}/bin/port" load "${old_port}-server" >/dev/null 2>&1 || true
    local waited=0 reachable=0
    while [[ $waited -lt 20 ]]; do
        if "${PORT_PREFIX}/bin/mysql" -u root -e "SELECT 1" >/dev/null 2>&1; then
            reachable=1; break
        fi
        sleep 1; waited=$((waited + 1))
    done
    if [[ $reachable -eq 0 ]]; then
        # Never install over a server we could not read: that is how "empty
        # database" turns into "lost database".
        print_err "Could not reach ${old_port} to dump its databases — nothing was changed"
        return 1
    fi

    local user_dbs dump_bin
    user_dbs=$("${PORT_PREFIX}/bin/mysql" -u root -N -e "SHOW DATABASES" 2>/dev/null \
        | grep -vE '^(information_schema|performance_schema|mysql|sys)$' || true)
    dump_bin="${PORT_PREFIX}/lib/${old_port}/bin/mariadb-dump"
    [[ -x "$dump_bin" ]] || dump_bin="${PORT_PREFIX}/bin/mysqldump"

    # --system=users rides along with the data: a series move that carries only
    # schemas silently drops every account that is not one of the defaults the
    # new datadir was initialised with.
    if [[ -n "$user_dbs" ]]; then
        dump_file="${dump_dir}/${old_port}-$(date +%Y%m%d-%H%M%S).sql"
        print_info "Dumping databases before the move: $(printf '%s' "$user_dbs" | tr '\n' ' ')"
        # shellcheck disable=SC2086
        if ! "$dump_bin" -u root --system=users --single-transaction --routines --events --databases $user_dbs > "$dump_file" 2>/dev/null; then
            print_err "Dump failed — staying on ${old_port}; nothing was changed"
            return 1
        fi
        print_ok "Dumped to ${dump_file}"
    else
        print_info "No user databases to carry over — saving the user accounts"
        dump_file="${dump_dir}/${old_port}-users-$(date +%Y%m%d-%H%M%S).sql"
        if ! "$dump_bin" -u root --system=users > "$dump_file" 2>/dev/null; then
            print_err "Dump failed — staying on ${old_port}; nothing was changed"
            return 1
        fi
        print_ok "Dumped user accounts to ${dump_file}"
    fi

    sudo "${PORT_PREFIX}/bin/port" unload "${old_port}-server" >/dev/null 2>&1 || true

    # 2. Install the new series, then make its client the default one so the
    #    init, root-auth and restore steps below all run against it.
    print_info "Installing ${new_port} (compiles from source on Intel — this can take a while)..."
    sudo -v || true
    if ! sudo "${PORT_PREFIX}/bin/port" -N install "$new_port" "${new_port}-server"; then
        print_err "${new_port} failed to install — staying on ${old_port}"
        sudo "${PORT_PREFIX}/bin/port" load "${old_port}-server" >/dev/null 2>&1 || true
        return 1
    fi
    sudo "${PORT_PREFIX}/bin/port" select --set mysql "$new_port" 2>/dev/null || true

    # 3. Initialise + start the new datadir and normalise root auth.
    MARIADB_PORT="$new_port"
    MARIADB=1
    configure_mariadb_ports

    # 4. Restore the user schemas.
    if [[ -n "$dump_file" && -s "$dump_file" ]]; then
        print_info "Restoring databases into ${new_port}..."
        # The fresh datadir already holds root@localhost and friends, so a plain
        # CREATE USER aborts the whole restore on the first duplicate. IF NOT
        # EXISTS keeps the account that is there and creates the ones that are
        # not; GRANT statements are idempotent.
        if sed 's/^CREATE USER /CREATE USER IF NOT EXISTS /' "$dump_file" | "${PORT_PREFIX}/bin/mysql" -u root; then
            print_ok "Databases restored"
        else
            print_err "Restore failed — the dump is kept at ${dump_file}"
            return 1
        fi
    fi

    print_ok "MariaDB now on ${new_port} (${old_port} left installed; its data dir ${PORT_PREFIX}/var/db/${old_port} is untouched)"
    return 0
}

# ---- PATH Management ----------------------------------------
manage_path() {
    # On Linux/apt, binaries are already in standard system paths (/usr/bin)
    if [[ $USE_APT == 1 ]]; then
        print_ok "php and mysql available via system PATH"
        return
    fi

    # On Arch/Omarchy, binaries live in /usr/bin (with /usr/local/bin/php shim
    # when php-legacy is active). Warn if Omarchy's mise PHP shim shadows it.
    if [[ ${USE_PACMAN:-0} == 1 ]]; then
        local path_php managed_php
        path_php=$(command -v php 2>/dev/null || true)
        managed_php=$(pacman_php_bin 2>/dev/null || true)
        if [[ -n "$path_php" && -n "$managed_php" && "$path_php" == *"/mise/shims/"* ]]; then
            print_note "PATH resolves 'php' to Omarchy's mise shim (${path_php}), which shadows phpup's ${managed_php}."
            print_info "To use phpup's PHP in terminals: mise use -g --rm php  (or invoke ${managed_php} directly)"
        else
            print_ok "php and mariadb available via system PATH"
        fi
        return
    fi

    # MacPorts backend — /opt/local must come BEFORE /usr/bin so the active
    # MacPorts php/mysql win over Apple's bundled binaries (e.g. /usr/bin/php
    # 7.3.x on Catalina). Two layers:
    #   1. /etc/paths.d/macports — self-heal if the pkg installer missed it
    #      (adds /opt/local to new login shells, but AFTER /usr/bin)
    #   2. SHELL_PROFILE prepend — the layer that actually beats /usr/bin
    if [[ $USE_PORTS == 1 ]]; then
        local macports_paths_file="$MACPORTS_PATHS_FILE"
        if [[ -f "$macports_paths_file" ]] && grep -q '^/opt/local/bin$' "$macports_paths_file" 2>/dev/null; then
            print_ok "MacPorts paths.d entry present (${macports_paths_file})"
        else
            printf '/opt/local/bin\n/opt/local/sbin\n' | sudo tee "$macports_paths_file" >/dev/null 2>&1
            print_ok "Created ${macports_paths_file} for new login shells"
        fi

        local marker="# phpup: keep MacPorts binaries ahead of system (/usr/bin)"
        local path_line='export PATH="/opt/local/bin:/opt/local/sbin:$PATH"'
        if grep -qF "$path_line" "$SHELL_PROFILE" 2>/dev/null; then
            print_ok "MacPorts binaries ahead of /usr/bin in ${SHELL_PROFILE}"
        else
            printf '\n%s\n%s\n' "$marker" "$path_line" >> "$SHELL_PROFILE"
            print_ok "Prepended /opt/local/bin to PATH in ${SHELL_PROFILE}"
        fi

        if [[ -x "${PORT_PREFIX}/bin/php" ]]; then
            print_ok "php available: ${PORT_PREFIX}/bin/php"
        fi
        if [[ -x "${PORT_PREFIX}/bin/mysql" ]] || [[ -x "${PORT_PREFIX}/bin/mariadb" ]]; then
            print_ok "mariadb client available: ${PORT_PREFIX}/bin/mysql"
        fi
        return
    fi

    # On macOS, brew is already in PATH. On Linux, ensure shellenv is in profile.
    if [[ "${OS_TYPE}" == "linux-gnu"* ]]; then
        if ! grep -q 'linuxbrew/bin/brew shellenv' "$SHELL_PROFILE" 2>/dev/null; then
            if [[ -f /home/linuxbrew/.linuxbrew/bin/brew ]]; then
                echo 'eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"' >> "$SHELL_PROFILE"
                print_ok "Added Homebrew to PATH in ${SHELL_PROFILE}"
            fi
        fi
    fi

    # Verify php and mysql are reachable
    local brew_bin="${BREW_PREFIX}/bin"
    if [[ -x "${brew_bin}/php" ]]; then
        print_ok "php available: ${brew_bin}/php"
    fi
    if [[ -x "${brew_bin}/mariadb" ]] || [[ -x "${brew_bin}/mysql" ]]; then
        print_ok "mariadb client available: ${brew_bin}/mariadb"
    fi
}

# ---- Dashboard Display --------------------------------------
show_banner() {
    # The version rides with the wordmark. The box is 29 columns wide, so the
    # right-hand padding is computed to survive a longer version string.
    local label="phpup v$(script_version)"
    local pad=$(( 29 - 9 - ${#label} ))
    (( pad < 1 )) && pad=1
    printf "\n"
    printf "┌─────────────────────────────┐\n"
    printf "│    ____  _   _ ____         │\n"
    printf "│   |  _ \\| | | |  _ \\  /\\    │\n"
    printf "│   | |_) | |_| | |_) | || |  │\n"
    printf "│   |  __/|  _  |  __/| || |  │\n"
    printf "│   |_|   |_| |_|_|    ||_|   │\n"
    printf "│         "
    printf "${YELLOW}▲${RESET} ${GREEN}▲${RESET} ${CYAN}▲${RESET}"
    printf "               │\n"
    printf "│         "
    # Default foreground: ANSI blue/cyan are the dark variants and vanish on
    # dark terminal themes, so the wordmark relies on weight, not hue.
    printf "${BOLD}phpup v%s${RESET}" "$(script_version)"
    printf "%${pad}s│\n" ""
    printf "└─────────────────────────────┘\n"
    printf "\n"
}

show_dashboard() {
    show_banner

    # Architecture line
    if [[ $USE_APT == 1 ]]; then
        printf "Architecture: ${CYAN}%s${RESET} | OS: ${CYAN}%s %s${RESET} | Package: ${CYAN}apt${RESET}\n" \
            "$ARCH" "$OS_DISTRO" "$OS_VERSION"
    elif [[ ${USE_PACMAN:-0} == 1 ]]; then
        printf "Architecture: ${CYAN}%s${RESET} | OS: ${CYAN}%s %s${RESET} | Package: ${CYAN}pacman${RESET}\n" \
            "$ARCH" "$OS_DISTRO" "$OS_VERSION"
    elif [[ $USE_PORTS == 1 ]]; then
        printf "Architecture: ${CYAN}%s${RESET} | OS: ${CYAN}%s %s${RESET} | Package: ${CYAN}port${RESET}\n" \
            "$ARCH" "$OS_NAME" "$OS_VERSION"
    else
        local brew_note=""
        [[ $INTEL_BREW_NO_BOTTLES == 1 ]] && brew_note=" (Intel — PHP builds from source)"
        printf "Architecture: ${CYAN}%s${RESET} | OS: ${CYAN}%s %s${RESET} | Homebrew: ${CYAN}%s${RESET}%s\n" \
            "$ARCH" "$OS_NAME" "$OS_VERSION" "$BREW_PREFIX" "$brew_note"
    fi
    printf "\n"

    # Stack Status
    printf "${BOLD}Your Web Stack:${RESET}\n"
    printf "~~~~~~~~~~~~~~~\n"

    printf "%-10s -----> " "Apache"
    if [[ $APACHE == 1 ]]; then
        printf "${GREEN}%s${RESET}\n" "$APACHE_VERSION"
    else
        printf "${RED}Not installed${RESET}\n"
    fi

    printf "%-10s -----> " "MariaDB"
    if [[ $MARIADB == 1 ]]; then
        printf "${GREEN}%s${RESET}\n" "$MARIADB_VERSION"
    else
        printf "${RED}Not installed${RESET}\n"
    fi

    printf "%-10s -----> " "PHP"
    if [[ $PHP == 1 ]]; then
        # A pre-release is not the stable release its number implies, so say so
        # here too, the way the Windows dashboard does.
        if php_is_prerelease "$PHP_VERSION"; then
            printf "${YELLOW}%s (pre-release)${RESET}\n" "$PHP_VERSION"
        else
            printf "${GREEN}%s${RESET}\n" "$PHP_VERSION"
        fi
    else
        printf "${RED}Not installed${RESET}\n"
    fi

    printf "%-10s -----> " "phpMyAdmin"
    if [[ $PHPMYADMIN == 1 ]]; then
        printf "${GREEN}%s${RESET}\n" "$PHPMYADMIN_VERSION"
    else
        printf "${RED}Not installed${RESET}\n"
    fi

    printf "\n"

    # Service Status
    printf "${BOLD}Service Status:${RESET}\n"
    printf "~~~~~~~~~~~~~~~\n"

    printf "%-10s -----> " "Apache"
    if [[ $APACHE == 1 ]]; then
        is_service_running apache && printf "${GREEN}Running${RESET}\n" || printf "${RED}Stopped${RESET}\n"
    else
        printf "${RED}Not available${RESET}\n"
    fi

    printf "%-10s -----> " "MariaDB"
    if [[ $MARIADB == 1 ]]; then
        is_service_running mariadb && printf "${GREEN}Running${RESET}\n" || printf "${RED}Stopped${RESET}\n"
    else
        printf "${RED}Not available${RESET}\n"
    fi

    # Label reflects HOW PHP is actually served here: a standalone PHP-FPM
    # service on apt/Linux, but mod_php inside Apache on macOS (both backends).
    if php_via_apache; then
        printf "%-10s -----> " "mod_php"
    else
        printf "%-10s -----> " "PHP-FPM"
    fi
    if [[ $PHP == 1 ]]; then
        if php_via_apache; then
            # mod_php runs inside Apache, so it shares Apache's state
            is_service_running php && printf "${GREEN}Running${RESET}\n" || printf "${RED}Stopped${RESET}\n"
        else
            local fpm_ver fpm_unit fpm_label
            fpm_ver=$(fpm_active_version || true)
            if [[ -n "$fpm_ver" ]]; then
                fpm_unit=$(fpm_unit_name "$fpm_ver")
                if [[ ${USE_PACMAN:-0} == 1 ]]; then
                    fpm_label=$(pacman_fpm_display_version "$fpm_ver")
                else
                    fpm_label="$fpm_ver"
                fi
                if systemctl is-active --quiet "$fpm_unit" 2>/dev/null; then
                    printf "${GREEN}Running${RESET} (%s)\n" "$fpm_label"
                else
                    printf "${RED}Stopped${RESET} (%s)\n" "$fpm_label"
                fi
            elif [[ -n "$(fpm_versions_installed)" ]]; then
                printf "${RED}FPM installed — none active${RESET}\n"
            else
                printf "${RED}Not installed${RESET}\n"
            fi
        fi
    else
        printf "${RED}Not available${RESET}\n"
    fi

    printf "\n"

    # Quick Info (only when stack is complete)
    if [[ $STACK == 1 ]]; then
        printf "${BOLD}Quick Info:${RESET}\n"
        printf "~~~~~~~~~~~\n"
        printf "Where to put website files?  ${CYAN}%s${RESET}\n" "$DOC_ROOT"
        [[ $DOC_ROOT != "$DEFAULT_DOC_ROOT" ]] || printf "How to test your PHP setup?  ${CYAN}http://localhost/phpinfo.php${RESET}\n"
        printf "Where to access phpMyAdmin?  ${CYAN}http://localhost/phpmyadmin${RESET}\n"
        printf "How to log into phpMyAdmin?  ${CYAN}Username: root | Password: [blank]${RESET}\n"
        printf "\n"
    fi

    # Commands
    # Partial-stack recovery notice: a component went missing (failed fu
    # apply, manual deletion, partial install). Install recovers only the
    # missing piece — websites, databases and settings are preserved.
    if [[ $STACK == 0 ]] && { [[ $APACHE == 1 || $MARIADB == 1 || $PHP == 1 || $PHPMYADMIN == 1 ]]; }; then
        printf "\n"
        print_warn "A partial web stack was detected — one or more components are missing."
        printf "  Install (I) will recover the missing components only.\n"
        printf "  Your websites, databases and settings are preserved.\n"
    fi

    printf "${BOLD}Stack Commands:${RESET}\n"
    printf "~~~~~~~~~~~~~~~\n"

    if [[ $STACK == 0 ]]; then
        printf "${CYAN}${UNDERLINE}I${RESET}${CYAN}nstall${RESET}  Install the PHP stack (recovers missing components).\n"
    else
        printf "${CYAN}${UNDERLINE}U${RESET}${CYAN}pdate${RESET}   Update components to latest versions.\n"
        printf "${CYAN}${UNDERLINE}R${RESET}${CYAN}estart${RESET}  Restart all services.\n"
        printf "${CYAN}${UNDERLINE}S${RESET}${CYAN}tart${RESET}    Start / Stop services.\n"
        printf "${CYAN}${UNDERLINE}B${RESET}${CYAN}ackup${RESET}   Back up all databases and users to an SQL file.\n"
        printf "${CYAN}${UNDERLINE}W${RESET}${CYAN}eb root${RESET} Change the directory Apache serves.\n"
        printf "${CYAN}${UNDERLINE}D${RESET}${CYAN}elete${RESET}   Delete the web stack.\n"
    fi
    printf "${CYAN}${UNDERLINE}Q${RESET}${CYAN}uit${RESET}     Quit this application.\n"

    printf "\n"
}

# ---- Port Availability --------------------------------------
# Whether a TCP port is already listening (ss on Linux, netstat elsewhere).
tcp_port_listening() {
    local port="$1"
    if command -v ss &>/dev/null 2>&1; then
        ss -ltn 2>/dev/null | awk -v p="$port" '$4 ~ ":" p "$" {found=1} END { exit !found }'
    else
        netstat -an 2>/dev/null | awk -v p="$port" '$4 ~ "[.]" p "$" && $6 == "LISTEN" {found=1} END { exit !found }'
    fi
}

# Whether the phpup-managed service that legitimately owns a port is active.
# Exempting it means restart/reinstall over a live phpup stack passes while a
# foreign stack (brew/getphp, ddev, docker, MAMP...) still trips the check.
port_owner_active() {
    local port="$1"
    if [[ $USE_APT == 1 ]]; then
        case "$port" in
            80)   systemctl is-active --quiet apache2 2>/dev/null && return 0 ;;
            3306) systemctl is-active --quiet mariadb 2>/dev/null && return 0 ;;
        esac
    elif [[ ${USE_PACMAN:-0} == 1 ]]; then
        case "$port" in
            80)   systemctl is-active --quiet httpd 2>/dev/null && return 0 ;;
            3306) systemctl is-active --quiet mariadb 2>/dev/null && return 0 ;;
        esac
    else
        case "$port" in
            80)   stack_proc -x httpd &>/dev/null && return 0 ;;
            3306) { stack_proc -x mariadbd &>/dev/null || stack_proc -x mysqld &>/dev/null; } && return 0 ;;
        esac
    fi
    return 1
}

# Best-effort name of the process holding a port.
# Linux: ss — sudo -n first (only succeeds with a cached credential, never
# prompts), then plain ss.
# macOS: lsof, because ss does not exist there. sudo -n is tried first for a
# reason: a root-owned listener (httpd, another stack's server) is INVISIBLE to
# an unprivileged lsof, so without it the holder would be reported as unknown
# even though the port is demonstrably busy.
# Falls back to a platform-correct hint when the holder can't be resolved.
port_holder_label() {
    local port="$1" out line label
    if command -v ss &>/dev/null; then
        out=$(sudo -n ss -ltnp 2>/dev/null || true)
        if [[ -z "$out" ]]; then
            out=$(ss -ltnp 2>/dev/null || true)
        fi
        line=$(printf '%s\n' "$out" | awk -v p="$port" '$4 ~ ":" p "$" {print; exit}')
        if [[ -n "$line" ]]; then
            label=$(printf '%s\n' "$line" | sed -n 's/.*users:(("\([^"]*\)",pid=\([0-9]*\).*/\1 (PID \2)/p' | head -1)
            if [[ -n "$label" ]]; then
                echo "$label"
                return
            fi
        fi
        echo "unknown (run: sudo ss -ltnp | grep ':$port')"
        return
    fi
    out=$(sudo -n lsof -nP -iTCP:"$port" -sTCP:LISTEN 2>/dev/null || true)
    if [[ -z "$out" ]]; then
        out=$(lsof -nP -iTCP:"$port" -sTCP:LISTEN 2>/dev/null || true)
    fi
    line=$(printf '%s\n' "$out" | awk '$1 != "COMMAND" && NF {print; exit}')
    if [[ -n "$line" ]]; then
        label=$(printf '%s' "$line" | awk '{print $1 " (PID " $2 ")"}')
        if [[ -n "$label" ]]; then
            # Name the binary too: lsof truncates both /opt/local/lib/mariadb-11.4/bin/mysqld
            # and /usr/local/opt/mariadb/bin/mariadbd to "mysqld", and telling them
            # apart is the whole point when two stacks share a Mac.
            local holder_pid holder_bin
            holder_pid=$(printf '%s' "$line" | awk '{print $2}')
            holder_bin=$(ps -o command= -p "$holder_pid" 2>/dev/null | awk '{print $1}')
            [[ -n "$holder_bin" ]] && label="${label} ${holder_bin}"
            echo "$label"
            return
        fi
    fi
    echo "unknown (run: sudo lsof -nP -iTCP:$port -sTCP:LISTEN)"
}

# Refuse to start when another stack holds the web/DB ports. Loud, not silent:
# without this, an apt systemctl start just fails with stderr swallowed and
# phpup still reports "[ OK ] Services started".
# An update can run with a foreign server on 3306, but phpup will not be able
# to start MariaDB afterwards. Say that before a 20-minute source build, not
# after it, and name which stack owns the port.
warn_foreign_ports() {
    local port
    for port in 80 3306; do
        if tcp_port_listening "$port" && ! port_owner_active "$port"; then
            print_warn "Port ${port} is already held by another stack — $(port_holder_label "$port")"
            print_warn "The update can continue, but phpup cannot start on ${port} until that stops."
        fi
    done
}

check_stack_ports_free() {
    local busy=0 port
    for port in 80 3306; do
        if tcp_port_listening "$port" && ! port_owner_active "$port"; then
            print_err "Port ${port} is in use by another stack — $(port_holder_label "$port")"
            busy=1
        fi
    done
    if [[ $busy == 1 ]]; then
        printf "${YELLOW}  Stop the other stack first, then run R or S to try again.${RESET}\n"
        return 1
    fi
    return 0
}

# ---- Service Management -------------------------------------
start_services() {
    # Refuse to start into ports another stack is holding.
    if ! check_stack_ports_free; then
        printf "\n"
        return 1
    fi
    print_info "Starting services..."
    # A branch that fails to bring a service up must not fall through to
    # "Services started". That is what the Windows side used to do, and it is how
    # a dead Apache got reported as healthy.
    local start_failed=0
    if [[ $USE_APT == 1 ]]; then
        # systemctl's failure used to be discarded with 2>/dev/null and the
        # function still printed "Services started". Verify each unit instead.
        if [[ $APACHE == 1 ]]; then
            sudo systemctl start apache2 2>/dev/null || true
            if ! systemctl is-active --quiet apache2; then
                print_err "Apache failed to start — check: journalctl -u apache2 -n 30"
                start_failed=1
            fi
        fi
        if [[ $MARIADB == 1 ]]; then
            sudo systemctl start mariadb 2>/dev/null || true
            if ! systemctl is-active --quiet mariadb; then
                print_err "MariaDB failed to start — check: journalctl -u mariadb -n 30"
                start_failed=1
            fi
        fi
        # Start only the ACTIVE FPM version — others stay stopped
        if [[ $PHP == 1 ]]; then
            local fpm_ver
            fpm_ver=$(fpm_active_version || true)
            if [[ -n "$fpm_ver" ]]; then
                sudo systemctl start "php${fpm_ver}-fpm" 2>/dev/null || true
                if ! systemctl is-active --quiet "php${fpm_ver}-fpm"; then
                    print_err "PHP ${fpm_ver}-fpm failed to start — check: journalctl -u php${fpm_ver}-fpm -n 30"
                    start_failed=1
                fi
            fi
        fi
    elif [[ ${USE_PACMAN:-0} == 1 ]]; then
        if [[ $APACHE == 1 ]]; then
            sudo systemctl start httpd 2>/dev/null || true
            if ! systemctl is-active --quiet httpd; then
                print_err "Apache failed to start — check: journalctl -u httpd -n 30"
                start_failed=1
            fi
        fi
        if [[ $MARIADB == 1 ]]; then
            sudo systemctl start mariadb 2>/dev/null || true
            if ! systemctl is-active --quiet mariadb; then
                print_err "MariaDB failed to start — check: journalctl -u mariadb -n 30"
                start_failed=1
            fi
        fi
        # Start only the ACTIVE FPM slot — the other stays stopped
        if [[ $PHP == 1 ]]; then
            local fpm_ver fpm_unit
            fpm_ver=$(fpm_active_version || true)
            if [[ -n "$fpm_ver" ]]; then
                fpm_unit=$(fpm_unit_name "$fpm_ver")
                sudo systemctl start "$fpm_unit" 2>/dev/null || true
                if ! systemctl is-active --quiet "$fpm_unit"; then
                    print_err "PHP-FPM (${fpm_unit}) failed to start — check: journalctl -u ${fpm_unit} -n 30"
                    start_failed=1
                fi
            fi
        fi
    elif [[ $USE_PORTS == 1 ]]; then
        if [[ $APACHE == 1 ]]; then
            sudo "${PORT_PREFIX}/bin/port" load apache2 >/dev/null 2>&1
            local apache_started=0
            for ((_i=0; _i<10; _i++)); do
                if stack_proc -x httpd &>/dev/null; then print_ok "Apache started on port 80"; apache_started=1; break; fi
                sleep 1
            done
            if [[ $apache_started == 0 ]]; then
                print_err "Apache may have failed to start — check ${LOGS_DIR}/apache_error.log"
                sudo "${PORT_PREFIX}/sbin/apachectl" configtest 2>&1 | tail -3
                start_failed=1
            fi
        fi
        if [[ $MARIADB == 1 ]]; then
            sudo "${PORT_PREFIX}/bin/port" load "${MARIADB_PORT}-server" >/dev/null 2>&1
            local mariadb_started=0
            for ((_i=0; _i<10; _i++)); do
                if { stack_proc -x mariadbd &>/dev/null || stack_proc -x mysqld &>/dev/null; }; then print_ok "MariaDB started"; mariadb_started=1; break; fi
                sleep 1
            done
            if [[ $mariadb_started == 0 ]]; then
                print_err "MariaDB failed to start — check ${PORT_PREFIX}/var/log/${MARIADB_PORT}/mariadb_error.log"
                start_failed=1
                tail -50 "${PORT_PREFIX}/var/log/${MARIADB_PORT}/mariadb_error.log" 2>/dev/null || \
                    tail -50 "${PORT_PREFIX}/var/db/${MARIADB_PORT}/"*.err 2>/dev/null || true
            fi
        fi
        # No PHP service — mod_php inside Apache
    else
        if [[ $APACHE == 1 ]]; then
            sudo "${BREW_PREFIX}/bin/apachectl" restart >/dev/null 2>&1
            sleep 1
            if stack_proc -x httpd &>/dev/null; then
                print_ok "Apache started on port 80"
            else
                print_err "Apache may have failed to start — check ${LOGS_DIR}/apache_error.log"
                sudo "${BREW_PREFIX}/bin/apachectl" configtest 2>&1 | tail -3
                start_failed=1
            fi
        fi

        if [[ $MARIADB == 1 ]]; then
            brew_services start mariadb
            local mariadb_started=0
            for ((_i=0; _i<5; _i++)); do
                if { stack_proc -x mariadbd &>/dev/null || stack_proc -x mysqld &>/dev/null; }; then print_ok "MariaDB started"; mariadb_started=1; break; fi
                sleep 1
            done
            if [[ $mariadb_started == 0 ]]; then
                print_err "MariaDB failed to start — check ${LOGS_DIR}/mariadb_error.log"
                start_failed=1
                tail -50 "${LOGS_DIR}/mariadb_error.log" 2>/dev/null || true
            fi
        fi

        # macOS serves PHP via mod_php inside Apache — no standalone FPM service
        # to start (that is an apt/Linux concept). Only drive it when Apache is
        # genuinely wired to FPM.
        if [[ $PHP == 1 ]] && ! php_via_apache; then
            local brew_php_svc
            brew_php_svc=$(brew_active_php)
            brew_services start "$brew_php_svc"
            for ((_i=0; _i<5; _i++)); do
                stack_proc -f "(^|/)php-fpm" &>/dev/null && { print_ok "PHP-FPM started"; break; }
                sleep 1
            done
            if ! stack_proc -f "(^|/)php-fpm" &>/dev/null; then
                print_err "PHP-FPM failed to start — check ${LOGS_DIR}/php_errors.log"
                start_failed=1
            fi
        fi
    fi
    sleep 2
    if [[ $start_failed -eq 1 ]]; then
        print_err "One or more services did not start — see the messages above."
        return 1
    fi
    print_ok "Services started"
}

stop_services() {
    print_info "Stopping services..."

    # Only OUR services count. If this stack is not running, say so instead of
    # reporting a stop that never happened — the pinned is_service_running makes
    # this accurate, so a neighbouring stack's processes no longer read as ours.
    if ! is_service_running apache && ! is_service_running mariadb && ! is_service_running php; then
        print_info "Services were not running"
        return 0
    fi

    if [[ $USE_APT == 1 ]]; then
        [[ $APACHE == 1 ]] && sudo systemctl stop apache2 2>/dev/null
        [[ $MARIADB == 1 ]] && sudo systemctl stop mariadb 2>/dev/null
        # php*-fpm glob does NOT match FPM units (systemd quirk) — stop each
        # installed FPM version explicitly so nothing is left running
        if [[ $PHP == 1 ]]; then
            local _f
            for _f in $(fpm_versions_installed); do
                sudo systemctl stop "php${_f}-fpm" 2>/dev/null || true
            done
        fi
    elif [[ ${USE_PACMAN:-0} == 1 ]]; then
        [[ $APACHE == 1 ]] && sudo systemctl stop httpd 2>/dev/null || true
        [[ $MARIADB == 1 ]] && sudo systemctl stop mariadb 2>/dev/null || true
        if [[ $PHP == 1 ]]; then
            local _f
            for _f in $(fpm_versions_installed); do
                sudo systemctl stop "$(fpm_unit_name "$_f")" 2>/dev/null || true
            done
        fi
    elif [[ $USE_PORTS == 1 ]]; then
        [[ $APACHE == 1 ]] && sudo "${PORT_PREFIX}/bin/port" unload apache2 >/dev/null 2>&1 || true
        [[ $MARIADB == 1 ]] && sudo "${PORT_PREFIX}/bin/port" unload "${MARIADB_PORT}-server" >/dev/null 2>&1 || true
        # Belt-and-braces: launchd will not restart after unload. Kill only the
        # ACTIVE backend's processes (prefix-pinned) so stopping the ports
        # stack never takes down a coexisting brew stack's httpd/mysqld.
        stack_kill -x httpd
        stack_kill -x mysqld mariadbd
    else
        # Kill the brew stack's httpd only (path-pinned; a coexisting ports
        # stack may be running its own httpd on another machine state)
        if [[ $APACHE == 1 ]] && [[ ${SKIP_APACHE_STOP:-0} != 1 ]] && is_service_running apache; then
            sudo "${BREW_PREFIX}/bin/apachectl" stop >/dev/null 2>&1
            sleep 1
            if ! stack_proc -x httpd &>/dev/null; then
                print_ok "Apache stopped"
            fi
        fi
        [[ $MARIADB == 1 ]] && brew_services stop mariadb
        stack_kill -x mysqld mariadbd
        # macOS serves PHP via mod_php INSIDE Apache — there is no standalone
        # FPM service in this stack, so do not drive (or kill) php-fpm.
        if [[ $PHP == 1 ]] && ! php_via_apache; then
            brew_services stop "$(brew_active_php)"
            stack_kill -f "(^|/)php-fpm"
        fi
    fi
    sleep 3

    # Verify rather than assume — never claim success while our services are
    # still up. Mirrors the loud start path (1.2.5): a stop that stopped nothing
    # (or silently failed) must not report OK.
    local _still=""
    # Apache is deliberately left running when a Homebrew restart is in flight
    # (the start phase restarts it), so it must not be counted as "still up" here.
    if [[ ${SKIP_APACHE_STOP:-0} != 1 ]]; then
        [[ $APACHE == 1 ]] && is_service_running apache && _still="Apache"
    fi
    [[ $MARIADB == 1 ]] && is_service_running mariadb && _still="${_still:+$_still, }MariaDB"
    # A standalone FPM service is separate from Apache; mod_php is already
    # covered by the Apache check above (same process).
    if [[ $PHP == 1 ]] && ! php_via_apache; then
        is_service_running php && _still="${_still:+$_still, }PHP"
    fi

    if [[ -n "$_still" ]]; then
        print_warn "Some services are still running — $_still"
        return 1
    fi
    print_ok "Services stopped"
}

restart_services() {
    # The Homebrew start path runs `apachectl restart`, which is itself a
    # stop+start — so stopping Apache here is redundant work AND a second sudo
    # authentication (the reported "asked for my password twice on R"). Let the
    # start phase own Apache. Ports genuinely needs its unload, and apt starts
    # with `systemctl start`, so neither of those is skipped.
    SKIP_APACHE_STOP=0
    [[ $USE_APT == 0 && ${USE_PACMAN:-0} == 0 && $USE_PORTS == 0 ]] && SKIP_APACHE_STOP=1
    stop_services
    SKIP_APACHE_STOP=0
    start_services || print_warn "Services did not start — see the messages above"
}

toggle_services() {
    local any_running=0
    is_service_running apache && any_running=1
    is_service_running mariadb && any_running=1
    is_service_running php && any_running=1

    if [[ $any_running == 1 ]]; then
        # Only announce a stop that actually happened (stop_services verifies
        # and explains itself on failure).
        if stop_services; then
            printf "\n${CYAN}Services stopped. Press S again to start them.${RESET}\n"
        fi
    else
        start_services || print_warn "Services did not start — see the messages above"
    fi
}

# ---- Apache Configuration -----------------------------------
configure_apache() {
    if [[ $USE_APT == 1 ]]; then
        configure_apache_apt
        return
    fi
    if [[ ${USE_PACMAN:-0} == 1 ]]; then
        configure_apache_pacman
        return
    fi
    if [[ $USE_PORTS == 1 ]]; then
        configure_apache_ports
        return
    fi

    local conf="${BREW_PREFIX}/etc/httpd/httpd.conf"

    if [[ ! -f "$conf" ]]; then
        print_err "Apache config not found: $conf"
        return 1
    fi

    # Backup original
    if [[ ! -f "${conf}.phpup.bak" ]]; then
        cp "$conf" "${conf}.phpup.bak"
    fi

    print_info "Configuring Apache..."

    sed -i.bak "s/Listen 8080/Listen 80/" "$conf"
    print_ok "Enabled port 80"

    sed -i.bak "s/#ServerName www.example.com:8080/ServerName localhost:80/g" "$conf"
    print_ok "Set ServerName to localhost:80"

    if [[ $DOC_ROOT == "$DEFAULT_DOC_ROOT" ]]; then
        sed -i.bak "s@${BREW_PREFIX}/var/www@$DOC_ROOT@g" "$conf"
        print_ok "Set DocumentRoot to ${DOC_ROOT}"
    fi

    sed -i.bak "s@${BREW_PREFIX}/var/log/httpd/error_log@${LOGS_DIR}/apache_error.log@g" "$conf"
    sed -i.bak "s@${BREW_PREFIX}/var/log/httpd/access_log@${LOGS_DIR}/apache_access.log@g" "$conf"
    print_ok "Routed logs to ${LOGS_DIR}"

    sed -i.bak "s@#LoadModule rewrite_module lib/httpd/modules/mod_rewrite.so@LoadModule rewrite_module lib/httpd/modules/mod_rewrite.so@g" "$conf"
    sed -i.bak "s/AllowOverride None/AllowOverride All/g" "$conf"
    print_ok "Enabled mod_rewrite"

    sed -i.bak "s/DirectoryIndex index.html/DirectoryIndex index.php index.html/" "$conf"
    print_ok "Added index.php to DirectoryIndex"

    # Linux-specific: change user/group to www-data
    if [[ "${OS_TYPE}" == "linux-gnu"* ]]; then
        sed -i.bak "s/User _www/User www-data/" "$conf"
        sed -i.bak "s/Group _www/Group www-data/" "$conf"
        print_ok "Set Apache user/group to www-data (Linux)"
    fi

    # PHP module — wired to the ACTIVE PHP formula. The module decides which
    # PHP serves requests, so it has to follow the formula phpup manages: a
    # line left pointing at another keg (meta 'php' vs a versioned php@X.Y)
    # means Apache serves a PHP that phpup can neither update nor switch, and
    # fu would relink the CLI while changing nothing that actually runs.
    local php_formula php_module_path current_mod
    php_formula=$(brew_active_php)
    php_module_path="${BREW_PREFIX}/opt/${php_formula}/lib/httpd/modules/libphp.so"

    if [[ -f "$php_module_path" ]]; then
        current_mod=$(grep -E '^[[:space:]]*LoadModule[[:space:]]+php_module[[:space:]]+' "$conf" 2>/dev/null | tail -1 | awk '{print $3}')
        if [[ "$current_mod" != "$php_module_path" ]]; then
            # Replace, never append: an existing line is exactly what stops the
            # wiring from following a switch. Same approach as the ports branch.
            sed -i.bak "/^LoadModule php[0-9]*_module /d" "$conf"
            printf "\\nLoadModule php_module %s\\n" "$php_module_path" >> "$conf"
            print_ok "Enabled php_module (${php_formula} — repointed from ${current_mod:-none})"
        else
            print_ok "Enabled php_module (${php_formula})"
        fi

        if ! grep -q '<FilesMatch \\.php$>' "$conf"; then
            cat >> "$conf" << 'PHPFILESMATCH'

<FilesMatch \.php$>
    SetHandler application/x-httpd-php
</FilesMatch>
PHPFILESMATCH
        fi
    else
        print_warn "PHP module not found (${php_module_path}) — PHP may not have installed correctly"
    fi

    # phpMyAdmin alias
    local pma_path="${BREW_PREFIX}/share/phpmyadmin"
    if ! grep -q "Alias /phpmyadmin" "$conf"; then
        cat >> "$conf" << PMAALIAS

Alias /phpmyadmin ${pma_path}
<Directory ${pma_path}/>
    Options Indexes FollowSymLinks MultiViews
    AllowOverride All
    Require local
</Directory>
PMAALIAS
    fi
    print_ok "Created phpMyAdmin alias"

    # Ensure www directory is writable by both user and Apache
    if [[ $DOC_ROOT == "$DEFAULT_DOC_ROOT" ]]; then
        sudo sh -c "chgrp -R _www '$DOC_ROOT' && chmod -R 775 '$DOC_ROOT'" 2>/dev/null || chgrp -R _www "$DOC_ROOT" && chmod -R 775 "$DOC_ROOT" 2>/dev/null || true
        print_ok "Set ${DOC_ROOT} group to _www (775)"
    fi

    # Clean up sed backup files
    rm -f "${conf}.bak"
}

# ---- Apache Configuration (apt) ------------------------------
configure_apache_apt() {
    local site_conf="/etc/apache2/sites-available/000-default.conf"
    local main_conf="/etc/apache2/apache2.conf"

    print_info "Configuring Apache (apt)..."

    sudo a2enmod rewrite 2>/dev/null
    print_ok "Enabled mod_rewrite"

    # Configure 000-default.conf — the default site
    if [[ -f "$site_conf" ]]; then
        if [[ ! -f "${site_conf}.phpup.bak" ]]; then
            sudo cp "$site_conf" "${site_conf}.phpup.bak"
        fi

        if [[ $DOC_ROOT == "$DEFAULT_DOC_ROOT" ]]; then
            sudo sed -i "s@DocumentRoot /var/www/html@DocumentRoot ${DOC_ROOT}@" "$site_conf"
            print_ok "Set DocumentRoot to ${DOC_ROOT}"

            # Add Directory grant for new doc root (default Apache policy denies non-/var/www paths)
            if ! grep -Fq "<Directory ${DOC_ROOT}>" "$site_conf" &&
                ! grep -Fq "<Directory \"${DOC_ROOT}\">" "$site_conf"; then
                sudo sed -i "s|</VirtualHost>|\t<Directory ${DOC_ROOT}>\n\t\tOptions Indexes FollowSymLinks\n\t\tAllowOverride All\n\t\tRequire all granted\n\t</Directory>\n\n</VirtualHost>|" "$site_conf"
                print_ok "Added Directory grant for ${DOC_ROOT}"
            fi
        fi

        # AllowOverride All for .htaccess
        sudo sed -i "s/AllowOverride None/AllowOverride All/g" "$site_conf"
        print_ok "Set AllowOverride All"

        sudo sed -i "s/DirectoryIndex index.html/DirectoryIndex index.php index.html/" "$site_conf"
        print_ok "Added index.php to DirectoryIndex"

        sudo sed -i "s@\${APACHE_LOG_DIR}/error.log@${LOGS_DIR}/apache_error.log@" "$site_conf"
        sudo sed -i "s@\${APACHE_LOG_DIR}/access.log@${LOGS_DIR}/apache_access.log@" "$site_conf"
        print_ok "Routed logs to ${LOGS_DIR}"
    fi

    # ServerName in apache2.conf
    if [[ -f "$main_conf" ]]; then
        if ! grep -q "ServerName localhost" "$main_conf"; then
            echo "ServerName localhost:80" | sudo tee -a "$main_conf" > /dev/null
            print_ok "Set ServerName to localhost:80"
        fi
    fi

    # Ensure www directory is writable by both user and Apache
    if [[ $DOC_ROOT == "$DEFAULT_DOC_ROOT" ]]; then
        sudo chgrp -R www-data "$DOC_ROOT" 2>/dev/null || true
        sudo chmod -R 775 "$DOC_ROOT" 2>/dev/null || true
        print_ok "Set ${DOC_ROOT} group to www-data (775)"
    fi

    # Ensure Apache can traverse the home directory (default 700 blocks www-data)
    chmod o+x "$HOME" 2>/dev/null || true

    # PHP-FPM integration — Apache proxies .php to the active FPM socket
    local fpm_ver
    fpm_ver=$(fpm_active_version || true)
    [[ -z "$fpm_ver" ]] && fpm_ver=$("$(apt_php_bin)" -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;' 2>/dev/null)
    if [[ -n "$fpm_ver" ]]; then
        wire_apache_fpm "$fpm_ver"
    fi

    # Reload Apache to apply changes
    sudo systemctl reload apache2 2>/dev/null || sudo systemctl start apache2 2>/dev/null
    print_ok "Apache configured"
}

# ---- Apache Configuration (pacman — Arch / Omarchy) ---------
configure_apache_pacman() {
    local conf="/etc/httpd/conf/httpd.conf"

    if [[ ! -f "$conf" ]]; then
        print_err "Apache config not found: $conf"
        return 1
    fi

    print_info "Configuring Apache (pacman)..."

    if [[ ! -f "${conf}.phpup.bak" ]]; then
        sudo cp "$conf" "${conf}.phpup.bak"
    fi

    # Enable mod_rewrite + FastCGI modules
    sudo sed -i 's|^#LoadModule rewrite_module modules/mod_rewrite.so|LoadModule rewrite_module modules/mod_rewrite.so|' "$conf"
    print_ok "Enabled mod_rewrite"

    # ServerName — stock Arch conf has commented "#ServerName www.example.com:80"
    if grep -q '^#ServerName www\.example\.com:80' "$conf" 2>/dev/null; then
        sudo sed -i 's|^#ServerName www\.example\.com:80|ServerName localhost:80|' "$conf"
        print_ok "Set ServerName to localhost:80"
    elif ! grep -q '^ServerName ' "$conf" 2>/dev/null; then
        echo "ServerName localhost:80" | sudo tee -a "$conf" > /dev/null
        print_ok "Set ServerName to localhost:80"
    fi

    if [[ $DOC_ROOT == "$DEFAULT_DOC_ROOT" ]]; then
        # DocumentRoot + its <Directory> block (Arch defaults to /srv/http)
        sudo sed -i "s@DocumentRoot \"/srv/http\"@DocumentRoot \"${DOC_ROOT}\"@" "$conf"
        sudo sed -i "s@<Directory \"/srv/http\">@<Directory \"${DOC_ROOT}\">@" "$conf"
        print_ok "Set DocumentRoot to ${DOC_ROOT}"

        # Ensure <Directory "${DOC_ROOT}"> allows .htaccess overrides + access
        if grep -q "<Directory \"${DOC_ROOT}\">" "$conf" 2>/dev/null; then
            if ! sudo sed -i "\|<Directory \"${DOC_ROOT}\">|,\|</Directory>|s/AllowOverride None/AllowOverride All/g" "$conf"; then
                print_err "Could not enable .htaccess overrides for ${DOC_ROOT}"
                return 1
            fi
            print_ok "Set AllowOverride All for ${DOC_ROOT}"
        else
            sudo tee -a "$conf" > /dev/null <<EOF

<Directory "${DOC_ROOT}">
    Options Indexes FollowSymLinks
    AllowOverride All
    Require all granted
</Directory>
EOF
            print_ok "Added Directory grant for ${DOC_ROOT}"
        fi
    fi

    sudo sed -i 's/DirectoryIndex index\.html$/DirectoryIndex index.php index.html/' "$conf"
    print_ok "Added index.php to DirectoryIndex"

    # Route Apache logs to ~/phpup/logs
    sudo sed -i "s|^ErrorLog .*|ErrorLog \"${LOGS_DIR}/apache_error.log\"|" "$conf"
    sudo sed -i "s|^[[:space:]]*CustomLog .*|    CustomLog \"${LOGS_DIR}/apache_access.log\" common|" "$conf"
    print_ok "Routed logs to ${LOGS_DIR}"

    # Ensure conf.d drop-ins are included (Arch ships this by default; self-heal if removed)
    sudo mkdir -p /etc/httpd/conf/conf.d 2>/dev/null || true
    if ! grep -q 'IncludeOptional conf/conf\.d/\*\.conf' "$conf" 2>/dev/null; then
        echo "IncludeOptional conf/conf.d/*.conf" | sudo tee -a "$conf" > /dev/null
    fi

    # Ensure www and logs directories are writable by both user and Apache (http)
    if [[ $DOC_ROOT == "$DEFAULT_DOC_ROOT" ]]; then
        sudo chgrp -R http "$DOC_ROOT" 2>/dev/null || true
        sudo chmod -R 775 "$DOC_ROOT" 2>/dev/null || true
        print_ok "Set ${DOC_ROOT} group to http (775)"
    fi
    sudo chgrp http "$LOGS_DIR" 2>/dev/null || true
    sudo chmod 2775 "$LOGS_DIR" 2>/dev/null || true

    # Ensure http user can traverse $HOME and ~/phpup (default 700 blocks http)
    chmod o+x "$HOME" "$BASE_DIR" 2>/dev/null || true

    # Arch's httpd.service ships ProtectHome=on, which blocks serving ~/phpup/www.
    # Add a phpup-managed systemd drop-in rather than editing /usr/lib/systemd.
    write_systemd_dropin httpd "$(printf '[Service]\nProtectHome=off')"
    print_ok "Configured httpd.service drop-in (ProtectHome=off)"

    # PHP-FPM integration — Apache proxies .php to the active FPM socket
    local fpm_slot
    fpm_slot=$(pacman_php_slot || fpm_active_version || true)
    if [[ -n "$fpm_slot" ]]; then
        wire_apache_fpm "$fpm_slot"
    fi

    sudo systemctl enable httpd 2>/dev/null || true
    sudo systemctl reload httpd 2>/dev/null || true
    print_ok "Apache configured"
}

# ---- Apache Configuration (MacPorts) ------------------------
configure_apache_ports() {
    local conf="${PORT_PREFIX}/etc/apache2/httpd.conf"
    if [[ ! -f "$conf" ]]; then print_err "Apache config not found: $conf"; return 1; fi
    if [[ ! -f "${conf}.phpup.bak" ]]; then sudo cp "$conf" "${conf}.phpup.bak"; fi
    print_info "Configuring Apache (MacPorts)..."

    # ServerName — stock conf has commented "ServerName www.example.com:80"
    sudo sed -i.bak "s/#ServerName www.example.com:80/ServerName localhost:80/g" "$conf"
    print_ok "Set ServerName to localhost:80"

    # DocumentRoot + its <Directory> block (both reference /opt/local/www/apache2/html)
    if [[ $DOC_ROOT == "$DEFAULT_DOC_ROOT" ]]; then
        sudo sed -i.bak "s@${PORT_PREFIX}/www/apache2/html@$DOC_ROOT@g" "$conf"
        print_ok "Set DocumentRoot to ${DOC_ROOT}"
    fi

    # Logs — handle both relative ("logs/error_log", ServerRoot-dependent) and absolute forms
    sudo sed -i.bak "s@^ErrorLog.*@ErrorLog ${LOGS_DIR}/apache_error.log@" "$conf"
    sudo sed -i.bak "s@^CustomLog.*@CustomLog ${LOGS_DIR}/apache_access.log combined@" "$conf"
    print_ok "Routed logs to ${LOGS_DIR}"

    # mod_rewrite — uncomment both possible stock spellings
    sudo sed -i.bak "s@#LoadModule rewrite_module lib/apache2/modules/mod_rewrite.so@LoadModule rewrite_module lib/apache2/modules/mod_rewrite.so@" "$conf"
    sudo sed -i.bak "s@#LoadModule rewrite_module modules/mod_rewrite.so@LoadModule rewrite_module modules/mod_rewrite.so@" "$conf"
    sudo sed -i.bak "s/AllowOverride None/AllowOverride All/g" "$conf"
    print_ok "Enabled mod_rewrite"

    sudo sed -i.bak "s/DirectoryIndex index.html/DirectoryIndex index.php index.html/" "$conf"
    print_ok "Added index.php to DirectoryIndex"

    # PHP module — strip-then-append (idempotent; fu→D→I cycles must not leave
    # dead lines). MacPorts' mod_phpXX.so exports "php_module" (no suffix).
    sudo sed -i.bak "/^LoadModule php[0-9]*_module /d" "$conf"
    local php_module="${PORT_PREFIX}/lib/apache2/modules/mod_${PHP_PORT}.so"
    if [[ -f "$php_module" ]]; then
        printf "\nLoadModule php_module %s\n" "$php_module" | sudo tee -a "$conf" > /dev/null
        if ! grep -q '<FilesMatch \\.php$>' "$conf"; then
            cat << 'PHPFILESMATCH' | sudo tee -a "$conf" > /dev/null

<FilesMatch \.php$>
    SetHandler application/x-httpd-php
</FilesMatch>
PHPFILESMATCH
        fi
        print_ok "Enabled ${PHP_PORT} module"
    else
        print_warn "PHP module not found (${php_module}) — PHP may not have installed correctly"
    fi

    # phpMyAdmin alias
    if ! grep -q "Alias /phpmyadmin" "$conf"; then
        cat << PMAALIAS | sudo tee -a "$conf" > /dev/null

Alias /phpmyadmin ${PMA_DIR}
<Directory ${PMA_DIR}/>
    Options Indexes FollowSymLinks MultiViews
    AllowOverride All
    Require local
</Directory>
PMAALIAS
    fi
    print_ok "Created phpMyAdmin alias"

    # www dir writable by Apache (macOS _www, same as brew path)
    if [[ $DOC_ROOT == "$DEFAULT_DOC_ROOT" ]]; then
        sudo chgrp -R _www "$DOC_ROOT" 2>/dev/null || true
        sudo chmod -R 775 "$DOC_ROOT" 2>/dev/null || true
        print_ok "Set ${DOC_ROOT} group to _www (775)"
    fi

    sudo rm -f "${conf}.bak"
}

# ---- PHP Configuration --------------------------------------
configure_php() {
    if [[ $USE_APT == 1 ]]; then
        configure_php_apt
        return
    fi
    if [[ ${USE_PACMAN:-0} == 1 ]]; then
        configure_php_pacman
        return
    fi
    if [[ $USE_PORTS == 1 ]]; then
        configure_php_ports
        return
    fi

    if [[ $PHP == 0 ]]; then
        print_warn "PHP not installed — skipping configuration"
        return
    fi

    local php_bin php_ini
    php_bin=$(stack_php_bin)
    php_ini="${BREW_PREFIX}/etc/php/$("${php_bin}" -n -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;' 2>/dev/null)/php.ini"

    # Fallback: ask THIS stack's binary where its ini lives — never bare `php`,
    # which on a dual-stack Mac answers with the neighbouring stack's ini.
    if [[ ! -f "$php_ini" ]]; then
        php_ini=$("${php_bin}" -r 'echo php_ini_loaded_file();' 2>/dev/null)
    fi
    if [[ ! -f "$php_ini" ]]; then
        php_ini=$("${php_bin}" -i 2>/dev/null | grep "Loaded Configuration File" | awk -F' => ' '{print $2}')
    fi

    if [[ ! -f "$php_ini" ]]; then
        print_warn "Could not locate php.ini — skipping PHP configuration"
        return
    fi

    if [[ ! -f "${php_ini}.phpup.bak" ]]; then
        cp "$php_ini" "${php_ini}.phpup.bak"
    fi

    print_info "Configuring PHP..."

    # Enable extensions only if the .so file exists for THIS stack's PHP, and
    # never for one that binary already provides statically. Both halves matter:
    # Homebrew compiles most extensions into the binary, so an `extension=` line
    # for one of those can only ever produce a startup warning — while reading
    # PHP_EXTENSION_DIR from bare `php` (MacPorts, on a dual-stack Mac) "found"
    # .so files belonging to the OTHER stack and enabled them here anyway.
    local ext_dir static_exts
    ext_dir=$("${php_bin}" -n -r 'echo PHP_EXTENSION_DIR;' 2>/dev/null)
    static_exts=$("${php_bin}" -n -m 2>/dev/null)
    local extensions=("curl" "fileinfo" "gd" "intl" "mbstring" "mysqli" "openssl" "pdo_mysql" "pdo_sqlite" "sodium" "sqlite3")
    for ext in "${extensions[@]}"; do
        if printf '%s\n' "$static_exts" | grep -qix "$ext"; then
            continue
        fi
        if [[ -f "${ext_dir}/${ext}.so" ]]; then
            sed -i.bak "s/^; *extension=${ext}/extension=${ext}/" "$php_ini" 2>/dev/null || true
        fi
    done
    print_ok "Enabled PHP extensions"

    apply_php_ini_policy "$php_ini"

    if grep -q "^;*opcache.enable=" "$php_ini" 2>/dev/null; then
        sed -i.bak "s/^;*opcache.enable=.*/opcache.enable=1/" "$php_ini"
        sed -i.bak "s/^;*opcache.memory_consumption=.*/opcache.memory_consumption=256/" "$php_ini"
        sed -i.bak "s/^;*opcache.interned_strings_buffer=.*/opcache.interned_strings_buffer=16/" "$php_ini"
        sed -i.bak "s/^;*opcache.max_accelerated_files=.*/opcache.max_accelerated_files=20000/" "$php_ini"
        print_ok "Configured OPCache (256MB, JIT-ready)"
    fi

    rm -f "${php_ini}.bak"
}

# ---- Session store ------------------------------------------
# Create the session directory and give the web server group write access while
# the developer stays the owner (same pattern as the document root). Setgid, so
# files written by the CLI and by the web server share one group: PHP has to be
# able to read and clean up both.
ensure_sessions_dir() {
    mkdir -p "$SESSIONS_DIR" 2>/dev/null || true
    sudo chgrp "$HTTPD_USER" "$SESSIONS_DIR" 2>/dev/null || chgrp "$HTTPD_USER" "$SESSIONS_DIR" 2>/dev/null || true
    sudo chmod 2775 "$SESSIONS_DIR" 2>/dev/null || chmod 2775 "$SESSIONS_DIR" 2>/dev/null || true
}

# ---- Shared php.ini policy ----------------------------------
# Apply the common phpup php.ini settings with set-or-append semantics.
# $1 = php.ini path, $2 = sed command (may include sudo; default sed -i.bak),
# $3 = append command (default tee -a), $4 = optional display label for the
# display_errors line (apt shows the ini context, e.g. "fpm").
apply_php_ini_policy() {
    local php_ini="$1"
    local sed_cmd="${2:-sed -i.bak}"
    local append_cmd="${3:-tee -a}"
    local label="$4"

    local key val
    set_ini_directive() {
        key="$1"; val="$2"
        if grep -q "^${key}" "$php_ini" 2>/dev/null; then
            # | delimiter: values carry slashes (error_log path)
            $sed_cmd "s|^${key}.*|${key} = ${val}|" "$php_ini" 2>/dev/null || true
        else
            echo "${key} = ${val}" | $append_cmd "$php_ini" > /dev/null
        fi
    }

    set_ini_directive display_errors On
    print_ok "Enabled display_errors${label:+ ($label)}"

    set_ini_directive error_log "${LOGS_DIR}/php_errors.log"
    print_ok "Set PHP error log to ${LOGS_DIR}/php_errors.log"

    for kv in "upload_max_filesize 50M" "post_max_size 55M" "max_execution_time 300" "max_input_time 300"; do
        set_ini_directive "${kv%% *}" "${kv#* }"
    done
    print_ok "Upload limits set: 50 MB files, 300s timeout"

    set_ini_directive session.gc_maxlifetime 14400
    print_ok "Session GC lifetime: 4 hours"

    ensure_sessions_dir
    set_ini_directive session.save_path "\"$SESSIONS_DIR\""
    print_ok "Session save path: ${SESSIONS_DIR}"
}

# ---- PHP Configuration (apt) ---------------------------------
configure_php_apt() {
    print_info "Configuring PHP (apt)..."
    local php_ver
    php_ver=$("$(apt_php_bin)" -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;' 2>/dev/null)
    local inis=("/etc/php/${php_ver}/fpm/php.ini" "/etc/php/${php_ver}/cli/php.ini")
    local php_ini found=0

    for php_ini in "${inis[@]}"; do
        [[ -f "$php_ini" ]] || continue
        found=1
        if [[ ! -f "${php_ini}.phpup.bak" ]]; then
            sudo cp "$php_ini" "${php_ini}.phpup.bak"
        fi

        apply_php_ini_policy "$php_ini" "sudo sed -i" "sudo tee -a" "$(basename "$(dirname "$php_ini")")"

        # OPCache (web runtime only — CLI keeps opcache off so phar tools work)
        if [[ "$php_ini" == *"/fpm/php.ini" ]] && grep -q "^;*opcache.enable=" "$php_ini" 2>/dev/null; then
            sudo sed -i "s/^;*opcache.enable=.*/opcache.enable=1/" "$php_ini"
            sudo sed -i "s/^;*opcache.memory_consumption=.*/opcache.memory_consumption=256/" "$php_ini"
            sudo sed -i "s/^;*opcache.interned_strings_buffer=.*/opcache.interned_strings_buffer=16/" "$php_ini"
            sudo sed -i "s/^;*opcache.max_accelerated_files=.*/opcache.max_accelerated_files=20000/" "$php_ini"
            print_ok "Configured OPCache (256MB, JIT-ready)"
        fi
    done

    if [[ $found == 0 ]]; then
        print_warn "Could not locate php.ini — skipping PHP configuration"
        return
    fi
    print_ok "PHP configured"
}

# ---- PHP Configuration (pacman — Arch / Omarchy) ------------
enable_php_extension_pacman() {
    local ini="$1" ext="$2"
    local active="^[[:space:]]*extension[[:space:]]*=[[:space:]]*(${ext}(\\.so)?|\"${ext}(\\.so)?\")([[:space:]]|;|$)"
    local stock="^;extension=${ext}([[:space:]]|;|$)"
    if grep -qE "$active" "$ini"; then
        # Older installs could activate both the example and the real entry.
        # Remove every active duplicate, then append one canonical entry.
        if [[ $(grep -cE "$active" "$ini") -gt 1 ]]; then
            sudo sed -i -E "/${active}/d" "$ini" || return 1
            printf 'extension=%s\n' "$ext" | sudo tee -a "$ini" > /dev/null || return 1
        fi
    elif grep -qE "$stock" "$ini"; then
        sudo sed -i -E "0,/${stock}/{s/^${stock}/extension=${ext}\\1/;}" "$ini"
    else
        printf 'extension=%s\n' "$ext" | sudo tee -a "$ini" > /dev/null
    fi
}

configure_php_pacman() {
    local slot="${1:-}"
    [[ -z "$slot" ]] && slot=$(pacman_php_slot || fpm_active_version || echo "php")

    local php_bin php_ini fpm_unit
    if [[ "$slot" == "php-legacy" ]]; then
        php_bin="/usr/bin/php-legacy"
        php_ini="/etc/php-legacy/php.ini"
        fpm_unit="php-fpm-legacy"
    else
        slot="php"
        php_bin="/usr/bin/php"
        php_ini="/etc/php/php.ini"
        fpm_unit="php-fpm"
    fi

    if [[ ! -f "$php_ini" ]]; then
        print_warn "Could not locate ${php_ini} — skipping PHP configuration"
        return
    fi

    print_info "Configuring PHP (pacman: ${slot})..."

    if [[ ! -f "${php_ini}.phpup.bak" ]]; then
        sudo cp "$php_ini" "${php_ini}.phpup.bak"
    fi

    # Enable extensions matching the apt set (skip statically compiled ones and
    # only enable .so modules that actually exist for this PHP slot).
    local ext_dir static_exts ext
    ext_dir=$("$php_bin" -n -r 'echo PHP_EXTENSION_DIR;' 2>/dev/null || true)
    static_exts=$("$php_bin" -n -m 2>/dev/null || true)
    local extensions=("bcmath" "bz2" "curl" "fileinfo" "gd" "iconv" "intl" "mbstring" "mysqli" "openssl" "pdo_mysql" "pdo_sqlite" "sodium" "sqlite3" "zip")
    for ext in "${extensions[@]}"; do
        if printf '%s\n' "$static_exts" | grep -qix "$ext"; then
            continue
        fi
        if [[ -n "$ext_dir" && -f "${ext_dir}/${ext}.so" ]]; then
            enable_php_extension_pacman "$php_ini" "$ext" || return 1
        fi
    done
    print_ok "Enabled PHP extensions (${slot})"

    # PHP < 8.5 (e.g. php-legacy 8.3) ships opcache as a loadable zend_extension;
    # PHP 8.5+ compiles Zend OPcache into core.
    if ! printf '%s\n' "$static_exts" | grep -qi 'Zend OPcache'; then
        if [[ -n "$ext_dir" && -f "${ext_dir}/opcache.so" ]]; then
            if grep -qE '^;[[:space:]]*zend_extension=opcache' "$php_ini" 2>/dev/null; then
                sudo sed -i -E 's|^;[[:space:]]*zend_extension=opcache|zend_extension=opcache|' "$php_ini" 2>/dev/null || true
            elif ! grep -qE '^[[:space:]]*zend_extension=opcache' "$php_ini" 2>/dev/null; then
                echo "zend_extension=opcache" | sudo tee -a "$php_ini" > /dev/null
            fi
        fi
    fi

    apply_php_ini_policy "$php_ini" "sudo sed -i" "sudo tee -a" "$slot"

    # OPCache (opcache.enable applies to web SAPIs; opcache.enable_cli defaults to 0)
    if grep -q "^;*opcache.enable=" "$php_ini" 2>/dev/null; then
        sudo sed -i "s/^;*opcache.enable=.*/opcache.enable=1/" "$php_ini"
        sudo sed -i "s/^;*opcache.memory_consumption=.*/opcache.memory_consumption=256/" "$php_ini"
        sudo sed -i "s/^;*opcache.interned_strings_buffer=.*/opcache.interned_strings_buffer=16/" "$php_ini"
        sudo sed -i "s/^;*opcache.max_accelerated_files=.*/opcache.max_accelerated_files=20000/" "$php_ini"
        print_ok "Configured OPCache (256MB, JIT-ready)"
    fi

    # Ensure logs dir is writable by http for php_errors.log
    sudo chgrp http "$LOGS_DIR" 2>/dev/null || true
    sudo chmod 2775 "$LOGS_DIR" 2>/dev/null || true

    # Arch's php-fpm / php-fpm-legacy units ship ProtectHome=true & ProtectSystem=full,
    # which blocks serving ~/phpup/www, writing sessions/logs, and PMA template cache.
    write_systemd_dropin "$fpm_unit" "$(printf '[Service]\nProtectHome=false\nReadWritePaths=%s /var/lib/phpmyadmin/tmp' "$BASE_DIR")"
    print_ok "Configured ${fpm_unit}.service drop-in (ProtectHome=false)"

    sudo systemctl enable "$fpm_unit" 2>/dev/null || true
    if systemctl is-active --quiet "$fpm_unit" 2>/dev/null; then
        sudo systemctl reload "$fpm_unit" 2>/dev/null || sudo systemctl restart "$fpm_unit" 2>/dev/null || true
    fi
    print_ok "PHP configured"
}

# ---- PHP Configuration (MacPorts) ---------------------------
configure_php_ports() {
    if [[ $PHP == 0 ]]; then print_warn "PHP not installed — skipping configuration"; return; fi
    local php_ini
    # Use the port-style name (php84, php85) — PHP_PORT tracks the active port
    # through fu switches. A dotted version (8.4) is NOT the MacPorts config dir.
    php_ini="${PORT_PREFIX}/etc/${PHP_PORT}/php.ini"

    # MacPorts ships only php.ini-development / php.ini-production — create php.ini.
    # Deliberate: dev tool → development template (loud errors, dev-friendly
    # timeouts). display_errors forced On below regardless; brew/apt ship
    # production defaults by comparison.
    if [[ ! -f "$php_ini" ]]; then
        sudo cp "${PORT_PREFIX}/etc/${PHP_PORT}/php.ini-development" "$php_ini" 2>/dev/null \
            || { print_warn "Could not create $php_ini — skipping PHP configuration"; return; }
        print_ok "Created php.ini from php.ini-development"
    fi
    if [[ ! -f "${php_ini}.phpup.bak" ]]; then sudo cp "$php_ini" "${php_ini}.phpup.bak"; fi

    print_info "Configuring PHP (MacPorts)..."
    # Extensions are auto-loaded from ${PORT_PREFIX}/var/db/${PHP_PORT}/*.ini (config-file-scan-dir)
    # — no extension= edits needed, but verify the mysql extensions loaded (warn only).
    if ! php -m 2>/dev/null | grep -qE 'mysqli|pdo_mysql'; then
        print_warn "mysqli/pdo_mysql not loaded — check that ${PHP_PORT}-mysql is installed"
    fi

    # MySQL socket wiring — REQUIRED for PHP↔MariaDB (mysqlnd has no matching default socket)
    local sock="${PORT_PREFIX}/var/run/${MARIADB_PORT}/mysqld.sock"
    for key in mysqli.default_socket pdo_mysql.default_socket mysql.default_socket; do
        if grep -q "^${key}" "$php_ini" 2>/dev/null; then
            sudo sed -i.bak "s@^${key}.*@${key} = ${sock}@" "$php_ini"
        else
            echo "${key} = ${sock}" | sudo tee -a "$php_ini" > /dev/null
        fi
    done
    print_ok "Pointed mysqli/pdo_mysql at ${sock}"

    apply_php_ini_policy "$php_ini" "sudo sed -i.bak" "sudo tee -a"

    # OPCache — compiled into php85 core (no php85-opcache port exists). Only
    # touch the settings if the runtime actually has the module loaded.
    if php -m 2>/dev/null | grep -qi 'Zend OPcache'; then
        if grep -q "^;*opcache.enable=" "$php_ini" 2>/dev/null; then
            sudo sed -i.bak "s/^;*opcache.enable=.*/opcache.enable=1/" "$php_ini"
            sudo sed -i.bak "s/^;*opcache.memory_consumption=.*/opcache.memory_consumption=256/" "$php_ini"
            sudo sed -i.bak "s/^;*opcache.interned_strings_buffer=.*/opcache.interned_strings_buffer=16/" "$php_ini"
            sudo sed -i.bak "s/^;*opcache.max_accelerated_files=.*/opcache.max_accelerated_files=20000/" "$php_ini"
            print_ok "Configured OPCache (256MB, JIT-ready)"
        fi
    fi

    sudo rm -f "${php_ini}.bak"
    print_ok "PHP configured (MacPorts)"
}

# ---- MariaDB Configuration ----------------------------------
configure_mariadb() {
    if [[ $USE_APT == 1 ]]; then
        configure_mariadb_apt
        return
    fi
    if [[ ${USE_PACMAN:-0} == 1 ]]; then
        configure_mariadb_pacman
        return
    fi
    if [[ $USE_PORTS == 1 ]]; then
        configure_mariadb_ports
        return
    fi

    if [[ $MARIADB == 0 ]]; then
        print_warn "MariaDB not installed — skipping configuration"
        return
    fi

    print_info "Configuring MariaDB..."

    # Start MariaDB to initialise data directory
    brew_services start mariadb
    sleep 3

    # Set blank root password with mysql_native_password plugin
    # brew MariaDB 12.3.2 defaults to unix_socket auth — only the OS user
    # named in the MariaDB account can connect.  PHP/PMA need native password.
    local mysql_user="${USER}"
    if mysql -u root -e "SELECT 1" &>/dev/null 2>&1; then
        mysql_user="root"
    elif mysql -u "${mysql_user}" -e "SELECT 1" &>/dev/null 2>&1; then
        : # current user works — will use it to ALTER root
    else
        mysql_user=""
    fi

    if [[ -n "$mysql_user" ]]; then
        mysql -u "${mysql_user}" -e "ALTER USER 'root'@'localhost' IDENTIFIED BY ''; FLUSH PRIVILEGES;" 2>/dev/null || true
        print_ok "MariaDB root password set to blank (native auth)"
    elif mysql -u root -h 127.0.0.1 -e "SELECT 1" &>/dev/null 2>&1; then
        print_ok "MariaDB root access confirmed (no password)"
    else
        # Fallback: reinitialize — but never destroy populated data.
        # A user with non-blank root auth reaches this branch; wiping
        # their data dir would be catastrophic. Preserve it instead.
        local brew_datadir="${BREW_PREFIX}/var/mysql"
        local datadir_populated=0
        if [[ -d "$brew_datadir" ]] && [[ -n "$(ls -A "$brew_datadir" 2>/dev/null)" ]]; then
            datadir_populated=1
        fi
        brew_services stop mariadb 2>/dev/null
        sleep 1
        if [[ $datadir_populated -eq 1 ]]; then
            local backup_dir
            backup_dir="${BREW_PREFIX}/var/mysql.backup-$(date +%Y%m%d-%H%M%S)"
            mv "$brew_datadir" "$backup_dir" 2>/dev/null || sudo mv "$brew_datadir" "$backup_dir" 2>/dev/null || true
            print_warn "MariaDB data dir preserved at ${backup_dir} — root access needs manual setup"
        else
            rm -rf "$brew_datadir" 2>/dev/null || true
        fi
        brew_services start mariadb
        sleep 5
        if mysql -u root -e "SELECT 1" &>/dev/null 2>&1; then
            mysql -u root -e "ALTER USER 'root'@'localhost' IDENTIFIED BY ''; FLUSH PRIVILEGES;" 2>/dev/null || true
            print_ok "MariaDB root password set to blank"
        else
            print_warn "Could not configure MariaDB root access — you may need to set it manually"
        fi
    fi

    # Configure my.cnf with error log
    local my_cnf="${BREW_PREFIX}/etc/my.cnf"
    if [[ ! -f "$my_cnf" ]]; then
        my_cnf="${BREW_PREFIX}/etc/my.cnf.d/server.cnf"
    fi

    if [[ -f "$my_cnf" ]] || [[ -d "$(dirname "$my_cnf")" ]]; then
        if ! grep -q "log-error" "$my_cnf" 2>/dev/null; then
            mkdir -p "$(dirname "$my_cnf")" 2>/dev/null || true
            echo "[mysqld]" >> "$my_cnf"
            echo "log-error = ${LOGS_DIR}/mariadb_error.log" >> "$my_cnf"
            print_ok "Set MariaDB error log to ${LOGS_DIR}/mariadb_error.log"
        fi
    else
        print_warn "Could not configure MariaDB my.cnf — log routing skipped"
    fi
}

# ---- MariaDB Configuration (apt) -----------------------------
configure_mariadb_apt() {
    print_info "Configuring MariaDB (apt)..."

    # Ensure MariaDB is running
    sudo systemctl start mariadb 2>/dev/null || true
    sleep 2

    # Set blank root password for TCP connections (switch from unix_socket auth)
    if sudo mysql -u root -e "SELECT 1" &>/dev/null 2>&1; then
        sudo mysql -u root -e "ALTER USER 'root'@'localhost' IDENTIFIED VIA mysql_native_password USING ''; FLUSH PRIVILEGES;" 2>/dev/null || true
        print_ok "MariaDB root access confirmed (no password via socket)"
    else
        print_warn "Could not connect to MariaDB as root — you may need to set a password manually"
    fi

    # Configure error log
    local mariadb_conf="/etc/mysql/mariadb.conf.d/50-server.cnf"
    if [[ -f "$mariadb_conf" ]]; then
        if ! grep -q "log_error" "$mariadb_conf" 2>/dev/null; then
            echo "log_error = ${LOGS_DIR}/mariadb_error.log" | sudo tee -a "$mariadb_conf" > /dev/null
            print_ok "Set MariaDB error log to ${LOGS_DIR}/mariadb_error.log"
        fi
    else
        print_warn "Could not configure MariaDB error log — config file not found"
    fi

    print_ok "MariaDB configured"
}

# ---- MariaDB Configuration (pacman — Arch / Omarchy) --------
configure_mariadb_pacman() {
    print_info "Configuring MariaDB (pacman)..."

    local datadir="/var/lib/mysql"
    # Arch does NOT initialize /var/lib/mysql on package install — do so only
    # when the datadir is genuinely empty. Never wipe populated data.
    if ! { sudo test -d "${datadir}/mysql" && [[ -n "$(sudo ls -A "${datadir}/mysql" 2>/dev/null)" ]]; }; then
        if ! sudo test -d "$datadir" || [[ -z "$(sudo ls -A "$datadir" 2>/dev/null)" ]]; then
            print_info "Initializing MariaDB data directory..."
            sudo mkdir -p "$datadir" 2>/dev/null || true
            sudo chown mysql:mysql "$datadir" 2>/dev/null || true
            if sudo mariadb-install-db --user=mysql --basedir=/usr --datadir="$datadir" >/dev/null 2>&1; then
                print_ok "Initialized MariaDB data directory (${datadir})"
            else
                print_warn "mariadb-install-db failed — data dir may need manual init"
            fi
        else
            print_warn "MariaDB data directory (${datadir}) is non-empty without mysql/ schema — leaving untouched"
        fi
    fi

    # Route MariaDB error log to ~/phpup/logs/mariadb_error.log via drop-in config
    chmod o+x "$HOME" "$BASE_DIR" "$LOGS_DIR" 2>/dev/null || true
    sudo touch "${LOGS_DIR}/mariadb_error.log" 2>/dev/null || true
    sudo chown mysql:mysql "${LOGS_DIR}/mariadb_error.log" 2>/dev/null || true

    # Arch's mariadb.service ships ProtectHome=true — grant read/write to LOGS_DIR
    write_systemd_dropin mariadb "$(printf '[Service]\nProtectHome=false\nReadWritePaths=%s' "$LOGS_DIR")"
    print_ok "Configured mariadb.service drop-in (ProtectHome=false)"

    local mariadb_conf="/etc/my.cnf.d/99-phpup.cnf"
    sudo mkdir -p /etc/my.cnf.d 2>/dev/null || true
    sudo tee "$mariadb_conf" > /dev/null <<EOF
[mysqld]
log_error = ${LOGS_DIR}/mariadb_error.log
EOF
    print_ok "Set MariaDB error log to ${LOGS_DIR}/mariadb_error.log"

    # Enable & start MariaDB and wait for socket readiness
    sudo systemctl enable mariadb 2>/dev/null || true
    sudo systemctl start mariadb 2>/dev/null || true
    local waited=0
    while [[ $waited -lt 10 ]]; do
        if sudo mariadb -u root -e "SELECT 1" &>/dev/null 2>&1; then
            break
        fi
        sleep 1
        waited=$((waited + 1))
    done

    # Set blank root password for TCP connections (switch from unix_socket auth)
    if sudo mariadb -u root -e "SELECT 1" &>/dev/null 2>&1; then
        sudo mariadb -u root -e "ALTER USER 'root'@'localhost' IDENTIFIED VIA mysql_native_password USING ''; FLUSH PRIVILEGES;" 2>/dev/null || true
        print_ok "MariaDB root access confirmed (no password via native auth)"
    elif mariadb -u root -e "SELECT 1" &>/dev/null 2>&1; then
        print_ok "MariaDB root access confirmed (no password)"
    else
        print_warn "Could not connect to MariaDB as root — you may need to set a password manually"
    fi

    print_ok "MariaDB configured"
}

# ---- MariaDB Configuration (MacPorts) ------------------------
configure_mariadb_ports() {
    if [[ $MARIADB == 0 ]]; then print_warn "MariaDB not installed — skipping configuration"; return; fi
    print_info "Configuring MariaDB (MacPorts)..."

    # 1. Enable networking — MacPorts macports-default.cnf ships with skip-networking
    #    (allows multiple mysql ports to coexist). phpup needs TCP + socket.
    if [[ -f "${PORT_PREFIX}/etc/${MARIADB_PORT}/macports-default.cnf" ]] && \
       grep -q "skip-networking" "${PORT_PREFIX}/etc/${MARIADB_PORT}/macports-default.cnf"; then
        sudo sed -i.bak "s/^skip-networking/#skip-networking/" \
            "${PORT_PREFIX}/etc/${MARIADB_PORT}/macports-default.cnf"
        print_ok "Enabled MariaDB networking (removed skip-networking)"
    fi

    # 2. Initialize data dir if empty (server port pre-creates /opt/local/var/db/<port> owned by _mysql)
    local datadir="${PORT_PREFIX}/var/db/${MARIADB_PORT}"
    # The mysql system schema ships 0700 _mysql, so an unprivileged `ls` answers
    # "permission denied" — an empty result that reads as "not initialised" and,
    # further down, as "safe to wipe". Both probes run under sudo, and emptiness
    # only counts when sudo could actually list the directory.
    datadir_initialized() {
        [[ -d "$datadir/mysql" ]] && [[ -n "$(sudo ls -A "$datadir/mysql" 2>/dev/null)" ]]
    }
    datadir_entries() {
        sudo ls -A "$datadir" 2>/dev/null
    }
    local datadir_entries_ok=0
    if sudo test -d "$datadir"; then datadir_entries_ok=1; fi
    if [[ $datadir_entries_ok -eq 1 ]] && [[ -z "$(datadir_entries)" ]]; then
        print_info "Initializing MariaDB data directory..."
        # Prefer --auth-root-authentication-method=normal (native-password root, no
        # unix_socket dance) — documented for MariaDB 10.4+ (12.3/11.4 both qualify).
        # Fall back to the default init and let the sudo-ALTER chain below handle auth.
        sudo -u _mysql "${PORT_PREFIX}/lib/${MARIADB_PORT}/bin/mariadb-install-db" \
            --datadir="$datadir" --auth-root-authentication-method=normal 2>/dev/null \
            || sudo -u _mysql "${PORT_PREFIX}/lib/${MARIADB_PORT}/bin/mariadb-install-db" \
                --datadir="$datadir" 2>/dev/null \
            || print_warn "mariadb-install-db failed — data dir may need manual init"
    fi
    # Verify the init actually produced the mysql system DB (privilege tables).
    # A partial/raced init leaves InnoDB files but no mysql/ dir — mariadbd then
    # aborts with "Table 'mysql.plugin' doesn't exist" (seen live 2026-08-13).
    # Wipe and retry once; a second failure surfaces as a warning, not a silent
    # "MariaDB started" false positive.
    if ! datadir_initialized; then
        # Never destroy data: a missing/broken mysql/ system schema with
        # user databases present is a corruption case, not a fresh-init
        # case. Only wipe a truly empty datadir; preserve anything else.
        if [[ $datadir_entries_ok -eq 1 ]] && [[ -n "$(datadir_entries)" ]]; then
            local preserve_dir
            preserve_dir="${PORT_PREFIX}/var/db/${MARIADB_PORT}.preserved-$(date +%Y%m%d-%H%M%S)"
            sudo mv "$datadir" "$preserve_dir" 2>/dev/null || true
            print_warn "MariaDB data dir preserved at ${preserve_dir} — re-initializing alongside it"
        else
            print_warn "MariaDB data dir incomplete — re-initializing"
        fi
        sudo "${PORT_PREFIX}/bin/port" unload "${MARIADB_PORT}-server" >/dev/null 2>&1
        sleep 1
        # Delete only what sudo could prove empty; an unreadable directory is
        # never treated as a discardable one, and this is re-probed here because
        # the datadir may have just been moved aside.
        local wipe_ok=0 wipe_entries=""
        if sudo test -d "$datadir"; then
            if wipe_entries=$(sudo ls -A "$datadir" 2>/dev/null); then wipe_ok=1; fi
        fi
        if [[ $wipe_ok -eq 1 ]] && [[ -z "$wipe_entries" ]]; then
            sudo rm -rf "$datadir" 2>/dev/null || true
        fi
        sudo mkdir -p "$datadir"
        sudo chown _mysql:_mysql "$datadir"
        sudo -u _mysql "${PORT_PREFIX}/lib/${MARIADB_PORT}/bin/mariadb-install-db" \
            --datadir="$datadir" --auth-root-authentication-method=normal 2>/dev/null \
            || sudo -u _mysql "${PORT_PREFIX}/lib/${MARIADB_PORT}/bin/mariadb-install-db" --datadir="$datadir" 2>/dev/null || true
        datadir_initialized || print_warn "MariaDB data dir still incomplete — manual init required"
    fi

    # 3. Start
    sudo "${PORT_PREFIX}/bin/port" load "${MARIADB_PORT}-server" >/dev/null 2>&1
    sleep 3

    # 4. Root auth: unix_socket → mysql_native_password, blank password (same reset as apt path).
    #    `sudo mysql -u root` works because the OS root user matches the root@localhost account
    #    via the unix_socket plugin. Use absolute client path (sudo may not keep /opt/local/bin).
    local mysqlc="${PORT_PREFIX}/bin/mysql"
    if sudo "$mysqlc" -u root -e "SELECT 1" &>/dev/null 2>&1; then
        sudo "$mysqlc" -u root -e "ALTER USER 'root'@'localhost' IDENTIFIED VIA mysql_native_password USING ''; FLUSH PRIVILEGES;" 2>/dev/null || true
        print_ok "MariaDB root password set to blank (native auth)"
    elif "$mysqlc" -u root -e "SELECT 1" &>/dev/null 2>&1; then
        "$mysqlc" -u root -e "ALTER USER 'root'@'localhost' IDENTIFIED VIA mysql_native_password USING ''; FLUSH PRIVILEGES;" 2>/dev/null || true
        print_ok "MariaDB root password set to blank"
    elif "$mysqlc" -u root -h 127.0.0.1 -e "SELECT 1" &>/dev/null 2>&1; then
        print_ok "MariaDB root access confirmed (no password)"
    else
        # Fallback: stop, wipe, re-init with native auth, restart
        print_warn "Could not connect as root — wiping and re-initializing data directory"
        sudo "${PORT_PREFIX}/bin/port" unload "${MARIADB_PORT}-server" >/dev/null 2>&1
        sleep 1
        sudo rm -rf "$datadir" 2>/dev/null || true
        sudo mkdir -p "$datadir"
        sudo chown _mysql:_mysql "$datadir"
        sudo -u _mysql "${PORT_PREFIX}/lib/${MARIADB_PORT}/bin/mariadb-install-db" \
            --datadir="$datadir" --auth-root-authentication-method=normal 2>/dev/null \
            || sudo -u _mysql "${PORT_PREFIX}/lib/${MARIADB_PORT}/bin/mariadb-install-db" --datadir="$datadir" 2>/dev/null || true
        sudo "${PORT_PREFIX}/bin/port" load "${MARIADB_PORT}-server" >/dev/null 2>&1
        sleep 5
        sudo "$mysqlc" -u root -e "ALTER USER 'root'@'localhost' IDENTIFIED VIA mysql_native_password USING ''; FLUSH PRIVILEGES;" 2>/dev/null || true
        print_ok "MariaDB root password set to blank"
    fi

    # 5. Error log in my.cnf (append to [mysqld] if missing)
    # NOTE: MariaDB runs as _mysql on MacPorts — ~/phpup/logs is user-owned and
    # _mysql cannot write there (mariadbd aborts: Permission denied). Use the
    # ports-native log dir instead; start_services() tails it on failure.
    local my_cnf="${PORT_PREFIX}/etc/${MARIADB_PORT}/my.cnf"
    local mariadb_log_dir="${PORT_PREFIX}/var/log/${MARIADB_PORT}"
    sudo mkdir -p "$mariadb_log_dir" 2>/dev/null || true
    sudo chown _mysql:_mysql "$mariadb_log_dir" 2>/dev/null || true
    if [[ -f "$my_cnf" ]] && ! grep -q "log-error" "$my_cnf" 2>/dev/null; then
        # MySQL/MariaDB require every option under a [group] — MacPorts' my.cnf
        # only contains a comment + !include, so append a [mysqld] header first.
        if ! grep -q "^\[mysqld\]" "$my_cnf" 2>/dev/null; then
            echo "[mysqld]" | sudo tee -a "$my_cnf" > /dev/null
        fi
        echo "log-error = ${mariadb_log_dir}/mariadb_error.log" | sudo tee -a "$my_cnf" > /dev/null
        print_ok "Set MariaDB error log to ${mariadb_log_dir}/mariadb_error.log"
    fi
}

# ---- phpMyAdmin Configuration -------------------------------
# Create the phpMyAdmin tmp dir and verify Apache can write it. $1 = dir,
# $2 = Apache group (_www on macOS, www-data on Linux).
ensure_pma_tmp() {
    local pma_tmp="$1" pma_group="$2"
    local pma_tmp_ok=0
    sudo sh -c "mkdir -p '$pma_tmp' && chgrp $pma_group '$pma_tmp' && chmod 775 '$pma_tmp'" 2>/dev/null && pma_tmp_ok=1
    if [[ $pma_tmp_ok == 0 ]]; then
        # stat syntax differs: -f (BSD/macOS) vs -c (GNU/Linux)
        local stat_out
        if [[ $OS_NAME == "macOS" ]]; then
            stat_out=$(stat -f '%Sg' "$pma_tmp" 2>/dev/null)
        else
            stat_out=$(stat -c '%G' "$pma_tmp" 2>/dev/null)
        fi
        [[ "$stat_out" == "$pma_group" ]] && pma_tmp_ok=1
    fi
    if [[ $pma_tmp_ok == 1 ]]; then
        print_ok "Created phpMyAdmin tmp directory"
    else
        print_warn "phpMyAdmin tmp dir not writable by Apache — run: sudo chgrp $pma_group '$pma_tmp' && sudo chmod 775 '$pma_tmp'"
    fi
}

configure_phpmyadmin() {
    if [[ $USE_APT == 1 ]]; then
        configure_phpmyadmin_apt
        return
    fi
    if [[ ${USE_PACMAN:-0} == 1 ]]; then
        configure_phpmyadmin_pacman
        return
    fi
    if [[ $USE_PORTS == 1 ]]; then
        configure_phpmyadmin_ports
        return
    fi

    if [[ $PHPMYADMIN == 0 ]]; then
        print_warn "phpMyAdmin not installed — skipping configuration"
        return
    fi

    local pma_conf="${BREW_PREFIX}/etc/phpmyadmin.config.inc.php"

    if [[ ! -f "$pma_conf" ]]; then
        print_warn "phpMyAdmin config not found — skipping"
        return
    fi

    if [[ ! -f "${pma_conf}.phpup.bak" ]]; then
        cp "$pma_conf" "${pma_conf}.phpup.bak"
    fi

    print_info "Configuring phpMyAdmin..."

    # Blowfish secret (brew config has trailing comment after '';). Per-install
    # random 32 bytes — never a static known-default. Remediate existing installs
    # too: the ≤1.0.1 static value 12345678901234567890123456789012 is replaced,
    # an already-random secret is left untouched (no rotation on re-configure).
    if grep -q "12345678901234567890123456789012" "$pma_conf" 2>/dev/null || \
       grep -q "\$cfg\['blowfish_secret'\] = '';" "$pma_conf" 2>/dev/null; then
        local pma_secret_val
        pma_secret_val=$(pma_secret)
        sed -i.bak "s/\$cfg\['blowfish_secret'\] = '.*';.*/\$cfg\['blowfish_secret'\] = '${pma_secret_val}';/" "$pma_conf"
    fi
    print_ok "Set blowfish secret"

    # Allow passwordless root login
    sed -i.bak "s/\$cfg\['Servers'\]\[\$i\]\['AllowNoPassword'\] = false;/\$cfg\['Servers'\]\[\$i\]\['AllowNoPassword'\] = true;/" "$pma_conf"
    print_ok "Enabled passwordless root login"

    # Disable version check — append if missing (brew default omits this directive)
    if grep -q "\$cfg\['VersionCheck'\]" "$pma_conf" 2>/dev/null; then
        sed -i.bak "s/\$cfg\['VersionCheck'\] = true;/\$cfg\['VersionCheck'\] = false;/" "$pma_conf"
    else
        echo "\$cfg['VersionCheck'] = false;" >> "$pma_conf"
    fi
    print_ok "Disabled version check"

    # Disable error reporting — append if missing
    if grep -q "\$cfg\['SendErrorReports'\]" "$pma_conf" 2>/dev/null; then
        sed -i.bak "s/\$cfg\['SendErrorReports'\] = 'ask';/\$cfg\['SendErrorReports'\] = 'never';/" "$pma_conf"
    else
        echo "\$cfg['SendErrorReports'] = 'never';" >> "$pma_conf"
    fi
    print_ok "Disabled error reporting"

    # Extend login cookie to 4 hours — append if missing
    if grep -q "\$cfg\['LoginCookieValidity'\]" "$pma_conf" 2>/dev/null; then
        sed -i.bak "s/\$cfg\['LoginCookieValidity'\] = 1440;/\$cfg\['LoginCookieValidity'\] = 14400;/" "$pma_conf"
    else
        echo "\$cfg['LoginCookieValidity'] = 14400;" >> "$pma_conf"
    fi
    print_ok "Extended login cookie to 4 hours"

    # Template cache directory — append if missing
    if grep -q "\$cfg\['TempDir'\]" "$pma_conf" 2>/dev/null; then
        sed -i.bak "s|\$cfg\['TempDir'\] = '/tmp';|\$cfg\['TempDir'\] = '${BREW_PREFIX}/share/phpmyadmin/tmp';|" "$pma_conf"
    else
        echo "\$cfg['TempDir'] = '${BREW_PREFIX}/share/phpmyadmin/tmp';" >> "$pma_conf"
    fi
    print_ok "Set TempDir for template cache"

    # Create phpMyAdmin tmp directory (required for template cache)
    ensure_pma_tmp "${BREW_PREFIX}/share/phpmyadmin/tmp" "_www"

    # Configure phpMyAdmin storage database (for bookmarks, relations, etc.)
    local pma_sql="${BREW_PREFIX}/share/phpmyadmin/sql/create_tables.sql"
    if [[ -f "$pma_sql" ]]; then
        if ! mysql -u root -e "USE pma" &>/dev/null 2>&1; then
            print_info "Setting up phpMyAdmin storage database..."
            # Replace phpmyadmin with pma in the SQL so the db is named 'pma'.
            # Match BOTH forms: backticked (`phpmyadmin`) and bare (USE phpmyadmin;)
            sed 's/phpmyadmin/pma/g' "$pma_sql" | mysql -u root 2>/dev/null || true
            # Grant pma user limited privileges for the storage tables.
            # MariaDB 12.x does NOT auto-create users on GRANT — CREATE USER first.
            mysql -u root -e "CREATE USER IF NOT EXISTS 'pma'@'localhost' IDENTIFIED BY ''; GRANT SELECT, INSERT, UPDATE, DELETE ON pma.* TO 'pma'@'localhost'; FLUSH PRIVILEGES;" 2>/dev/null || true
        fi
        # Add storage config if not already present
        # Table list mirrors phpup.ps1 Get-PmaStorageConfig — keep both in sync
        # with phpMyAdmin's upstream sql/create_tables.sql.
        if ! grep -q "Servers\[\\\$i\]\['pmadb'\]" "$pma_conf" 2>/dev/null; then
            cat >> "$pma_conf" << 'PMASTORAGE'

/**
 * phpMyAdmin configuration storage settings.
 */
$cfg['Servers'][$i]['pmadb'] = 'pma';
$cfg['Servers'][$i]['bookmarktable'] = 'pma__bookmark';
$cfg['Servers'][$i]['relation'] = 'pma__relation';
$cfg['Servers'][$i]['table_info'] = 'pma__table_info';
$cfg['Servers'][$i]['table_coords'] = 'pma__table_coords';
$cfg['Servers'][$i]['pdf_pages'] = 'pma__pdf_pages';
$cfg['Servers'][$i]['column_info'] = 'pma__column_info';
$cfg['Servers'][$i]['history'] = 'pma__history';
$cfg['Servers'][$i]['table_uiprefs'] = 'pma__table_uiprefs';
$cfg['Servers'][$i]['tracking'] = 'pma__tracking';
$cfg['Servers'][$i]['userconfig'] = 'pma__userconfig';
$cfg['Servers'][$i]['recent'] = 'pma__recent';
$cfg['Servers'][$i]['favorite'] = 'pma__favorite';
$cfg['Servers'][$i]['users'] = 'pma__users';
$cfg['Servers'][$i]['usergroups'] = 'pma__usergroups';
$cfg['Servers'][$i]['navigationhiding'] = 'pma__navigationhiding';
$cfg['Servers'][$i]['savedsearches'] = 'pma__savedsearches';
$cfg['Servers'][$i]['central_columns'] = 'pma__central_columns';
$cfg['Servers'][$i]['designer_settings'] = 'pma__designer_settings';
$cfg['Servers'][$i]['export_templates'] = 'pma__export_templates';
PMASTORAGE
            print_ok "Configured phpMyAdmin storage database"
        fi
    else
        print_info "phpMyAdmin storage tables not found — skipping storage setup"
    fi

    rm -f "${pma_conf}.bak"
}

# ---- phpMyAdmin Configuration (apt) --------------------------
configure_phpmyadmin_apt() {
    print_info "Configuring phpMyAdmin (apt)..."

    # Use conf.d override — works across all phpMyAdmin versions without fragile sed
    local pma_override="/etc/phpmyadmin/conf.d/phpup.php"
    sudo mkdir -p /etc/phpmyadmin/conf.d 2>/dev/null || true
    # Capture the existing blowfish secret BEFORE the overwriting heredoc below
    # erases it — re-appending the SAME value keeps re-configures idempotent
    # (a fresh random secret per run would rotate PMA cookies/sessions on every U).
    local pma_secret_val
    pma_secret_val=$(sed -n "s/.*'\([0-9a-f]\{32\}\)'.*/\1/p" "$pma_override" 2>/dev/null | tail -1)
    [[ -n "$pma_secret_val" ]] || pma_secret_val=$(pma_secret)
    # Capture the existing control pass BEFORE the rewrite below erases it —
    # reuse keeps config and MariaDB in lock-step (a fresh pass per run would
    # desync whenever MariaDB is unreachable at configure time).
    local pma_pass=""
    pma_pass=$(grep -oP "(?<=controlpass'\] = ')[^']*" "$pma_override" 2>/dev/null | head -1)
    [[ -n "$pma_pass" ]] || pma_pass=$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')
    sudo tee "$pma_override" > /dev/null <<'PMACONF'
<?php
// phpup — phpMyAdmin configuration overrides
// Scoped to phpMyAdmin only: silence twig 3.21 deprecation notices on PHP 8.5.
// Warnings/errors are NOT suppressed — only E_DEPRECATED.
error_reporting(E_ALL & ~E_DEPRECATED);
$cfg['VersionCheck'] = false;
$cfg['SendErrorReports'] = 'never';
$cfg['LoginCookieValidity'] = 14400;
$cfg['TempDir'] = '/var/lib/phpmyadmin/tmp';
PMACONF
    # Blowfish secret: PMA warns on missing (temporary key). Always (re)append the
    # captured/generated 32-byte secret so the file is complete after the heredoc
    # rewrite without rotating it.
    echo "\$cfg['blowfish_secret'] = '${pma_secret_val}';" | sudo tee -a "$pma_override" > /dev/null
    print_ok "Applied phpMyAdmin overrides (performance, 4h cookie, blowfish secret)"

    # Tarball install: phpMyAdmin ships without config.inc.php (uses config.default.php
    # internally). Create one that loads /etc/conf.d/ overrides so AllowNoPassword
    # and other phpup settings take effect.
    local tarball_conf="/usr/share/phpmyadmin/config.inc.php"
    if [[ ! -f "$tarball_conf" ]] || ! grep -q "conf.d" "$tarball_conf" 2>/dev/null; then
        sudo tee "$tarball_conf" > /dev/null <<'CONFDINCLUDE'
<?php
// phpup — load distro conf.d overrides + AllowNoPassword
$conf_d_dir = '/etc/phpmyadmin/conf.d/';
if (is_dir($conf_d_dir)) {
    foreach (glob($conf_d_dir . '*.php') as $conf_file) {
        include $conf_file;
    }
}
// AllowNoPassword for root (conf.d loads before $cfg['Servers'] is populated)
$cfg['Servers'][1]['AllowNoPassword'] = true;
CONFDINCLUDE
        print_ok "Created tarball config with conf.d include"
    fi

    # Create phpMyAdmin tmp directory (required for template cache).
    # NOT under /usr/share: Debian's php-fpm unit ships ProtectSystem=full,
    # which makes /usr read-only to the FPM process, so a tmp dir there is
    # unwritable no matter the permissions (is_writable false in web context).
    ensure_pma_tmp "/var/lib/phpmyadmin/tmp" "www-data"

    # Configure phpMyAdmin storage database (named 'pma', matching the Mac path).
    # Debian's dbconfig-common skips DB creation under noninteractive, so the
    # controluser it references in config-db.php never exists — create it here.
    local pma_sql="/usr/share/phpmyadmin/sql/create_tables.sql"
    if [[ -f "$pma_sql" ]]; then
        if ! mariadb -u root -e "USE pma" &>/dev/null 2>&1; then
            print_info "Setting up phpMyAdmin storage database..."
            # Rename the db to 'pma' throughout the SQL (backticked and bare
            # forms — Debian's script uses `USE phpmyadmin;` without backticks)
            sed 's/phpmyadmin/pma/g' "$pma_sql" | mariadb -u root 2>/dev/null || true
        fi
        # Align the pma control user only while MariaDB is reachable — the
        # update flow stops services before configuring, and a silent ALTER
        # failure would drift the config controlpass away from the DB, which
        # breaks PMA's controluser login.
        if mariadb -u root -e "SELECT 1" &>/dev/null 2>&1; then
            # MariaDB 12.x does NOT auto-create users on GRANT — CREATE USER first.
            if mariadb -u root -e "CREATE USER IF NOT EXISTS 'pma'@'localhost' IDENTIFIED BY '${pma_pass}'; ALTER USER 'pma'@'localhost' IDENTIFIED BY '${pma_pass}'; GRANT SELECT, INSERT, UPDATE, DELETE ON pma.* TO 'pma'@'localhost'; FLUSH PRIVILEGES;"; then
                if MYSQL_PWD="$pma_pass" mariadb -u pma -e "SELECT 1" &>/dev/null 2>&1; then
                    print_ok "Configured phpMyAdmin storage database (pma)"
                else
                    print_warn "pma control-user password set but login verification failed"
                fi
            else
                print_warn "Could not set the pma control-user password"
            fi
        else
            print_warn "MariaDB not running — pma control-user alignment skipped (keeping existing pass)"
        fi
        # Wire controluser + storage into the override using server index 1
        # (avoids $cfg['Servers'] array_key issue when conf.d loads early).
        sudo tee -a "$pma_override" > /dev/null <<EOF
\$cfg['Servers'][1]['controluser'] = 'pma';
\$cfg['Servers'][1]['controlpass'] = '${pma_pass}';
\$cfg['Servers'][1]['pmadb'] = 'pma';
EOF
    else
        print_info "phpMyAdmin storage tables not found — skipping storage setup"
    fi

    # Ubuntu's dbconfig-common (or an old backup restored before this rename)
    # can leave the stock 'phpmyadmin' control DB behind; we wire phpMyAdmin
    # to 'pma' instead, so drop the stock copy — but only when it holds just
    # the pma__* control tables (never a DB with user data).
    if mariadb -u root -e "USE phpmyadmin" &>/dev/null 2>&1; then
        local nonstock
        nonstock=$(mariadb -u root -N -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='phpmyadmin' AND table_name NOT LIKE 'pma__%'" 2>/dev/null)
        if [[ "${nonstock:-1}" == "0" ]]; then
            mariadb -u root -e "DROP DATABASE phpmyadmin; DROP USER IF EXISTS 'phpmyadmin'@'localhost';" 2>/dev/null || true
            print_ok "Removed duplicate stock phpmyadmin control database"
        fi
    fi

    # Ensure Apache alias is configured (apt package may skip this in noninteractive mode)
    local pma_apache_conf="/etc/apache2/conf-available/phpmyadmin.conf"
    if [[ ! -f "$pma_apache_conf" ]]; then
        sudo tee "$pma_apache_conf" > /dev/null <<'PMACONF'
Alias /phpmyadmin /usr/share/phpmyadmin
<Directory /usr/share/phpmyadmin>
    Options FollowSymLinks
    DirectoryIndex index.php
    Require all granted
</Directory>
PMACONF
        print_ok "Created Apache phpMyAdmin alias"
    fi
    sudo a2enconf phpmyadmin 2>/dev/null || true
    sudo systemctl reload apache2 2>/dev/null || true

    print_ok "phpMyAdmin configured"
}

# ---- phpMyAdmin Configuration (pacman — Arch / Omarchy) -----
configure_phpmyadmin_pacman() {
    print_info "Configuring phpMyAdmin (pacman)..."

    local pma_dir
    pma_dir=$(pma_path)
    if [[ ! -f "$pma_dir/index.php" ]]; then
        print_err "phpMyAdmin entry point is missing at $pma_dir"
        return 1
    fi

    # Use conf.d override — works across all phpMyAdmin versions without fragile sed
    local pma_override="/etc/phpmyadmin/conf.d/phpup.php"
    sudo mkdir -p /etc/phpmyadmin/conf.d 2>/dev/null || true

    # Preserve existing blowfish secret and controlpass across re-configures
    local pma_secret_val pma_pass=""
    pma_secret_val=$(sed -n "s/.*'\([0-9a-f]\{32\}\)'.*/\1/p" "$pma_override" 2>/dev/null | tail -1)
    [[ -n "$pma_secret_val" ]] || pma_secret_val=$(pma_secret)
    pma_pass=$(grep -oP "(?<=controlpass'\] = ')[^']*" "$pma_override" 2>/dev/null | head -1)
    [[ -n "$pma_pass" ]] || pma_pass=$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')

    sudo tee "$pma_override" > /dev/null <<'PMACONF'
<?php
// phpup — phpMyAdmin configuration overrides (Arch / Omarchy)
// Scoped to phpMyAdmin only: silence twig deprecation notices on newer PHP.
error_reporting(E_ALL & ~E_DEPRECATED);
$cfg['VersionCheck'] = false;
$cfg['SendErrorReports'] = 'never';
$cfg['LoginCookieValidity'] = 14400;
$cfg['TempDir'] = '/var/lib/phpmyadmin/tmp';
PMACONF
    echo "\$cfg['blowfish_secret'] = '${pma_secret_val}';" | sudo tee -a "$pma_override" > /dev/null
    print_ok "Applied phpMyAdmin overrides (performance, 4h cookie, blowfish secret)"

    # Wire config.inc.php to load /etc/phpmyadmin/conf.d/*.php + AllowNoPassword
    local main_pma_conf="${pma_dir}/config.inc.php"
    if [[ "$pma_dir" == "/usr/share/webapps/phpMyAdmin" && -f /etc/webapps/phpmyadmin/config.inc.php ]]; then
        main_pma_conf="/etc/webapps/phpmyadmin/config.inc.php"
    fi
    if [[ ! -f "$main_pma_conf" ]] || ! grep -q "conf.d" "$main_pma_conf" 2>/dev/null; then
        sudo tee "$main_pma_conf" > /dev/null <<'CONFDINCLUDE'
<?php
// phpup — load conf.d overrides + AllowNoPassword
$conf_d_dir = '/etc/phpmyadmin/conf.d/';
if (is_dir($conf_d_dir)) {
    foreach (glob($conf_d_dir . '*.php') as $conf_file) {
        include $conf_file;
    }
}
// AllowNoPassword for root (conf.d loads before $cfg['Servers'] is populated)
$cfg['Servers'][1]['AllowNoPassword'] = true;
CONFDINCLUDE
        print_ok "Created phpMyAdmin config with conf.d include"
    fi

    # Template cache directory outside /usr (FPM ships ProtectSystem=full)
    ensure_pma_tmp "/var/lib/phpmyadmin/tmp" "http"

    # Configure phpMyAdmin storage database (named 'pma')
    local pma_sql="${pma_dir}/sql/create_tables.sql"
    if [[ -f "$pma_sql" ]]; then
        if ! mariadb -u root -e "USE pma" &>/dev/null 2>&1; then
            print_info "Setting up phpMyAdmin storage database..."
            sed 's/phpmyadmin/pma/g' "$pma_sql" | mariadb -u root 2>/dev/null || true
        fi
        if mariadb -u root -e "SELECT 1" &>/dev/null 2>&1; then
            if mariadb -u root -e "CREATE USER IF NOT EXISTS 'pma'@'localhost' IDENTIFIED BY '${pma_pass}'; ALTER USER 'pma'@'localhost' IDENTIFIED BY '${pma_pass}'; GRANT SELECT, INSERT, UPDATE, DELETE ON pma.* TO 'pma'@'localhost'; FLUSH PRIVILEGES;"; then
                if MYSQL_PWD="$pma_pass" mariadb -u pma -e "SELECT 1" &>/dev/null 2>&1; then
                    print_ok "Configured phpMyAdmin storage database (pma)"
                else
                    print_warn "pma control-user password set but login verification failed"
                fi
            else
                print_warn "Could not set the pma control-user password"
            fi
        else
            print_warn "MariaDB not running — pma control-user alignment skipped (keeping existing pass)"
        fi
        sudo tee -a "$pma_override" > /dev/null <<EOF
\$cfg['Servers'][1]['controluser'] = 'pma';
\$cfg['Servers'][1]['controlpass'] = '${pma_pass}';
\$cfg['Servers'][1]['pmadb'] = 'pma';
\$cfg['Servers'][1]['bookmarktable'] = 'pma__bookmark';
\$cfg['Servers'][1]['relation'] = 'pma__relation';
\$cfg['Servers'][1]['table_info'] = 'pma__table_info';
\$cfg['Servers'][1]['table_coords'] = 'pma__table_coords';
\$cfg['Servers'][1]['pdf_pages'] = 'pma__pdf_pages';
\$cfg['Servers'][1]['column_info'] = 'pma__column_info';
\$cfg['Servers'][1]['history'] = 'pma__history';
\$cfg['Servers'][1]['table_uiprefs'] = 'pma__table_uiprefs';
\$cfg['Servers'][1]['tracking'] = 'pma__tracking';
\$cfg['Servers'][1]['userconfig'] = 'pma__userconfig';
\$cfg['Servers'][1]['recent'] = 'pma__recent';
\$cfg['Servers'][1]['favorite'] = 'pma__favorite';
\$cfg['Servers'][1]['users'] = 'pma__users';
\$cfg['Servers'][1]['usergroups'] = 'pma__usergroups';
\$cfg['Servers'][1]['navigationhiding'] = 'pma__navigationhiding';
\$cfg['Servers'][1]['savedsearches'] = 'pma__savedsearches';
\$cfg['Servers'][1]['central_columns'] = 'pma__central_columns';
\$cfg['Servers'][1]['designer_settings'] = 'pma__designer_settings';
\$cfg['Servers'][1]['export_templates'] = 'pma__export_templates';
EOF
    else
        print_info "phpMyAdmin storage tables not found — skipping storage setup"
    fi

    # Apache alias drop-in for /phpmyadmin
    local pma_apache_conf="/etc/httpd/conf/conf.d/phpup-phpmyadmin.conf"
    sudo mkdir -p /etc/httpd/conf/conf.d 2>/dev/null || true
    sudo tee "$pma_apache_conf" > /dev/null <<EOF
Alias /phpmyadmin "${pma_dir}"
<Directory "${pma_dir}">
    Options FollowSymLinks
    DirectoryIndex index.php
    AllowOverride All
    Require all granted
</Directory>
EOF
    print_ok "Configured Apache phpMyAdmin alias (${pma_apache_conf})"
    sudo systemctl reload httpd 2>/dev/null || true

    print_ok "phpMyAdmin configured"
}

# ---- phpMyAdmin Configuration (MacPorts) ---------------------
configure_phpmyadmin_ports() {
    print_info "Configuring phpMyAdmin (MacPorts)..."
    if [[ $PHPMYADMIN == 0 ]]; then
        print_warn "phpMyAdmin not installed — skipping configuration"
        return
    fi

    # Tarball install (no port): use the conf.d override pattern from the apt
    # path so overrides live under /opt/local/etc (preserved across upgrades).
    local pma_override_dir="${PORT_PREFIX}/etc/phpmyadmin/conf.d"
    local pma_override="${pma_override_dir}/phpup.php"
    sudo mkdir -p "$pma_override_dir" 2>/dev/null || true
    # Capture the existing blowfish secret BEFORE the overwriting heredoc below
    # erases it — re-appending the SAME value keeps re-configures idempotent
    # (a fresh random secret per run would rotate PMA cookies/sessions on every U).
    local pma_secret_val
    pma_secret_val=$(sed -n "s/.*'\([0-9a-f]\{32\}\)'.*/\1/p" "$pma_override" 2>/dev/null | tail -1)
    [[ -n "$pma_secret_val" ]] || pma_secret_val=$(pma_secret)
    sudo tee "$pma_override" > /dev/null <<'PMACONF'
<?php
// phpup — phpMyAdmin configuration overrides (MacPorts)
error_reporting(E_ALL & ~E_DEPRECATED);
$cfg['VersionCheck'] = false;
$cfg['SendErrorReports'] = 'never';
$cfg['LoginCookieValidity'] = 14400;
PMACONF
    # TempDir needs shell expansion (quoted heredoc above), so append separately
    echo "\$cfg['TempDir'] = '${PMA_DIR}/tmp';" | sudo tee -a "$pma_override" > /dev/null
    # Blowfish secret: PMA warns on missing (temporary key) — ports path writes
    # none by default. Always (re)append the captured/generated 32-byte secret so
    # the file is complete after the heredoc rewrite without rotating it.
    echo "\$cfg['blowfish_secret'] = '${pma_secret_val}';" | sudo tee -a "$pma_override" > /dev/null
    print_ok "Set blowfish secret"
    print_ok "Applied phpMyAdmin overrides (performance, 4h cookie)"

    # Storage wiring is part of the rewrite, not an append-if-missing: phpMyAdmin
    # needs a table name for every feature, and a file that only named pmadb made
    # it report "configuration storage is not completely configured" forever,
    # because the missing lines could never be added once pmadb was present.
    # Host is forced to TCP — MacPorts' socket lives in a versioned run dir that
    # PHP's mysqli does not default to (login would fail with "No such file").
    sudo tee -a "$pma_override" > /dev/null <<'PMASTORAGE'

$cfg['Servers'][1]['host'] = '127.0.0.1';
$cfg['Servers'][1]['controluser'] = 'pma';
$cfg['Servers'][1]['controlpass'] = '';
$cfg['Servers'][1]['pmadb'] = 'pma';
$cfg['Servers'][1]['bookmarktable'] = 'pma__bookmark';
$cfg['Servers'][1]['relation'] = 'pma__relation';
$cfg['Servers'][1]['table_info'] = 'pma__table_info';
$cfg['Servers'][1]['table_coords'] = 'pma__table_coords';
$cfg['Servers'][1]['pdf_pages'] = 'pma__pdf_pages';
$cfg['Servers'][1]['column_info'] = 'pma__column_info';
$cfg['Servers'][1]['history'] = 'pma__history';
$cfg['Servers'][1]['table_uiprefs'] = 'pma__table_uiprefs';
$cfg['Servers'][1]['tracking'] = 'pma__tracking';
$cfg['Servers'][1]['userconfig'] = 'pma__userconfig';
$cfg['Servers'][1]['recent'] = 'pma__recent';
$cfg['Servers'][1]['favorite'] = 'pma__favorite';
$cfg['Servers'][1]['users'] = 'pma__users';
$cfg['Servers'][1]['usergroups'] = 'pma__usergroups';
$cfg['Servers'][1]['navigationhiding'] = 'pma__navigationhiding';
$cfg['Servers'][1]['savedsearches'] = 'pma__savedsearches';
$cfg['Servers'][1]['central_columns'] = 'pma__central_columns';
$cfg['Servers'][1]['designer_settings'] = 'pma__designer_settings';
$cfg['Servers'][1]['export_templates'] = 'pma__export_templates';
PMASTORAGE
    print_ok "Configured phpMyAdmin storage database (pma, TCP host)"

    # Tarball ships without config.inc.php — create one that loads the conf.d
    # overrides so AllowNoPassword and the rest take effect.
    local tarball_conf="${PMA_DIR}/config.inc.php"
    if [[ ! -f "$tarball_conf" ]] || ! grep -q "conf.d" "$tarball_conf" 2>/dev/null; then
        sudo tee "$tarball_conf" > /dev/null <<CONFDINCLUDE
<?php
// phpup — load MacPorts conf.d overrides + AllowNoPassword
\$conf_d_dir = '${pma_override_dir}/';
if (is_dir(\$conf_d_dir)) {
    foreach (glob(\$conf_d_dir . '*.php') as \$conf_file) {
        include \$conf_file;
    }
}
\$cfg['Servers'][1]['AllowNoPassword'] = true;
CONFDINCLUDE
        print_ok "Created tarball config with conf.d include"
    fi

    # Create phpMyAdmin tmp directory (required for template cache)
    ensure_pma_tmp "${PMA_DIR}/tmp" "_www"

    # Configure phpMyAdmin storage database (named 'pma')
    local pma_sql="${PMA_DIR}/sql/create_tables.sql"
    # MacPorts installs the client at the versioned path (no /opt/local/bin/mysql)
    local mysqlc="${PORT_PREFIX}/lib/${MARIADB_PORT}/bin/mysql"
    [[ -x "$mysqlc" ]] || mysqlc="${PORT_PREFIX}/bin/mysql"
    if [[ -f "$pma_sql" ]]; then
        if ! "$mysqlc" -u root -e "USE pma" &>/dev/null 2>&1; then
            print_info "Setting up phpMyAdmin storage database..."
            # Rename the db to 'pma' throughout the SQL
            sed 's/phpmyadmin/pma/g' "$pma_sql" | "$mysqlc" -u root 2>/dev/null || true
        fi
        # The control user is created and granted on EVERY run, outside the
        # "schema missing" branch: the pma schema can outlive the account that
        # reads it (a MariaDB series move restores the schema into a datadir
        # whose users are the init defaults), and that is exactly how phpMyAdmin
        # ends up reporting an access-denied control user.
        # MariaDB 12.x does NOT auto-create users on GRANT — CREATE USER first.
        if ! "$mysqlc" -u root -e "CREATE USER IF NOT EXISTS 'pma'@'localhost' IDENTIFIED BY ''; GRANT SELECT, INSERT, UPDATE, DELETE ON pma.* TO 'pma'@'localhost'; FLUSH PRIVILEGES;" 2>"${LOGS_DIR}/pma_user.err"; then
            print_warn "Could not create the phpMyAdmin control user: $(head -1 "${LOGS_DIR}/pma_user.err" 2>/dev/null)"
        fi
        rm -f "${LOGS_DIR}/pma_user.err"
        # Verify it the way phpMyAdmin will use it: over TCP, as the override says.
        if "$mysqlc" -u pma -h 127.0.0.1 -e "SELECT 1" >/dev/null 2>&1; then
            print_ok "Control user 'pma' reaches the storage schema over TCP"
        else
            print_warn "Control user 'pma' cannot log in over TCP — extended features will stay disabled"
        fi
    else
        print_info "phpMyAdmin storage tables not found — skipping storage setup"
    fi

    print_ok "phpMyAdmin configured (MacPorts)"
}

# ---- Install Command ----------------------------------------
cmd_install() {
    if [[ $STACK == 1 ]]; then
        print_err "Stack is already installed. Use U to update or D to delete first."
        printf "\\n"
        read -r -p "Press Enter to continue..."
        return
    fi

    printf "\n${BOLD}phpup — Install Web Stack${RESET}\n\n"

    # macOS version check — pre-11 Big Sur compiles PHP from source
    if [[ $OS_MAJOR -lt 11 && $OS_NAME == "macOS" ]]; then
        printf "${YELLOW}ℹ  macOS ${OS_VERSION} detected — PHP will be compiled from source.${RESET}\n"
        printf "${YELLOW}   This takes longer and needs Xcode CLT.  macOS 11+ has pre-built bottles.${RESET}\n\n"
    fi

    # Q4: macOS below the supported floor is not viable for a modern stack.
    # Numeric compare — a lexicographic string compare would let 10.6–10.9 slip
    # through ('6' > '1' at the third char), so derive minor from OS_VERSION.
    if [[ $USE_PORTS == 1 ]]; then
        local os_minor min_major min_minor
        os_minor=$(echo "$OS_VERSION" | cut -d. -f2)
        min_major="${MACPORTS_MIN_OS%%.*}"
        min_minor="${MACPORTS_MIN_OS##*.}"
        if [[ $OS_MAJOR -lt $min_major ]] || { [[ $OS_MAJOR -eq $min_major ]] && [[ "$os_minor" =~ ^[0-9]+$ ]] && [[ $os_minor -lt $min_minor ]]; }; then
            printf "${RED}macOS ${OS_VERSION} is below the supported floor (10.15 Catalina).${RESET}\n"
            printf "${RED}This machine is not viable as a dev machine for a modern web stack — no package manager\n"
            printf "${RED}(Homebrew or MacPorts) can deliver a current PHP/Apache/MariaDB here.${RESET}\n\n"
            read -r -p "Press Enter to return to the dashboard..."
            return
        fi
    fi

    # Prerequisites
    check_prerequisites

    # Establish sudo credential early (extends 5-minute timeout)
    sudo -v || true

    # Create directories
    if [[ $DOC_ROOT == "$DEFAULT_DOC_ROOT" ]]; then
        mkdir -p "$DOC_ROOT"
        print_ok "Created directory: ${DOC_ROOT}"
    fi

    mkdir -p "$LOGS_DIR"
    print_ok "Created directory: ${LOGS_DIR}"

    # Install packages (apt or brew)
    if [[ $USE_APT == 1 ]]; then
        printf "\n"
        print_info "Installing packages via apt..."
        printf "\n"
        apt_update_quiet
        [[ $APACHE == 0 ]] && sudo DEBIAN_FRONTEND=noninteractive apt install -y apache2 && APACHE=1
        if [[ $MARIADB == 0 ]]; then
            ensure_mariadb_repo || true
            sudo DEBIAN_FRONTEND=noninteractive apt install -y mariadb-server && MARIADB=1
        fi
        if [[ $PHP == 0 ]]; then
            # Install latest stable PHP (8.2+) via ondrej/php repo — mirrors Windows/macOS behaviour
            ensure_php_repo
            local php_latest
            php_latest=$(latest_php_version)
            if [[ -n "$php_latest" ]]; then
                print_info "Installing latest PHP ${php_latest} (ondrej/php repo)..."
                if install_php_version_apt "$php_latest"; then
                    PHP=1
                else
                    print_warn "Versioned install failed — falling back to distro default PHP"
                    sudo DEBIAN_FRONTEND=noninteractive apt install -y php php-curl php-fileinfo php-gd php-intl php-mbstring php-mysql php-sqlite3 php-fpm && PHP=1
                fi
            else
                print_warn "Could not detect latest PHP — installing distro default"
                sudo DEBIAN_FRONTEND=noninteractive apt install -y php php-curl php-fileinfo php-gd php-intl php-mbstring php-mysql php-sqlite3 php-fpm && PHP=1
            fi
        fi
        if [[ $PHPMYADMIN == 0 ]]; then
            local pma_latest
            pma_latest=$(latest_pma_version)
            if [[ -n "$pma_latest" ]] && install_pma_tarball "$pma_latest" /usr/share/phpmyadmin; then
                PHPMYADMIN=1
            else
                print_warn "phpMyAdmin tarball download failed — falling back to apt package"
                sudo DEBIAN_FRONTEND=noninteractive apt install -y phpmyadmin && PHPMYADMIN=1
            fi
        fi

    elif [[ ${USE_PACMAN:-0} == 1 ]]; then
        printf "\n"
        print_info "Installing packages via pacman..."
        printf "\n"
        local pkgs_to_install=()
        [[ $APACHE == 0 ]] && pkgs_to_install+=(apache)
        [[ $MARIADB == 0 ]] && pkgs_to_install+=(mariadb)
        local php_slot
        php_slot=$(pacman_php_slot || echo php)
        if ! pacman_php_ready "$php_slot"; then
            local -a slot_packages
            read -r -a slot_packages <<< "$(pacman_php_pkgs "$php_slot")"
            pkgs_to_install+=("${slot_packages[@]}")
        fi
        if [[ ${#pkgs_to_install[@]} -gt 0 ]]; then
            # Never run partial `-Sy <pkg>` upgrades on Arch/Omarchy: install from
            # the current sync DB first, and only fall back to a full `-Syu` if
            # mirrors have moved ahead of the local sync DB.
            if ! sudo pacman -S --needed --noconfirm "${pkgs_to_install[@]}"; then
                print_warn "Local sync DB may be behind mirrors — running full system sync + install..."
                pacman_sysupgrade --needed "${pkgs_to_install[@]}" || true
            fi
            pacman -Q apache &>/dev/null && APACHE=1
            { pacman -Q mariadb &>/dev/null || pacman -Q mariadb-lts &>/dev/null; } && MARIADB=1
        fi
        if ! pacman_php_ready "$php_slot"; then
            print_err "Required PHP packages for $php_slot are missing. Run Install again to retry."
            read -r -p "Press Enter to return to the dashboard..."
            return 1
        fi
        detect_php
        if [[ $PHPMYADMIN == 0 ]]; then
            local pma_latest
            pma_latest=$(latest_pma_version)
            if [[ -n "$pma_latest" ]] && install_pma_tarball "$pma_latest" /usr/share/phpmyadmin; then
                PHPMYADMIN=1
            else
                print_warn "phpMyAdmin tarball download failed — falling back to pacman package"
                sudo pacman -S --needed --noconfirm phpmyadmin && detect_phpmyadmin
            fi
        fi

    elif [[ $USE_PORTS == 1 ]]; then
        install_macports || { print_err "MacPorts bootstrap failed"; read -r -p "Press Enter..."; return; }
        export PATH="${PORT_PREFIX}/bin:${PORT_PREFIX}/sbin:${PATH}"

        # Install the newest series in the ports tree. The pinned defaults are
        # only a fallback for when the tree cannot be read — following them is
        # what left this Mac on MariaDB 12.3 after 13.1 shipped.
        local latest_php_port latest_mariadb_port
        latest_php_port=$(ports_latest_php)
        latest_mariadb_port=$(ports_latest_mariadb)
        if [[ $PHP == 0 && -n "$latest_php_port" ]]; then PHP_PORT="$latest_php_port"; fi
        if [[ $MARIADB == 0 && -n "$latest_mariadb_port" ]]; then MARIADB_PORT="$latest_mariadb_port"; fi

        printf "\n"; print_info "Installing packages via MacPorts (compiled from source — this can take a long time on Intel)..."; printf "\n"
        # Source builds take hours — refresh the sudo credential before each long command
        sudo -v || true
        [[ $APACHE == 0 ]] && sudo "${PORT_PREFIX}/bin/port" -N install apache2 && APACHE=1
        if [[ $MARIADB == 0 ]]; then
            sudo -v || true
            if sudo "${PORT_PREFIX}/bin/port" -N install "${MARIADB_PORT}" "${MARIADB_PORT}-server"; then
                MARIADB=1
            else
                print_warn "${MARIADB_PORT} failed — falling back to mariadb-11.4 (LTS)"
                MARIADB_PORT="mariadb-11.4"
                sudo "${PORT_PREFIX}/bin/port" -N install "${MARIADB_PORT}" "${MARIADB_PORT}-server" && MARIADB=1
            fi
        fi
        if [[ $PHP == 0 ]]; then
            sudo -v || true
            sudo "${PORT_PREFIX}/bin/port" -N install "${PHP_PORT}" "${PHP_PORT}-apache2handler" "${PHP_PORT}-mysql" \
                "${PHP_PORT}-curl" "${PHP_PORT}-gd" "${PHP_PORT}-intl" "${PHP_PORT}-mbstring" \
                "${PHP_PORT}-sqlite" "${PHP_PORT}-openssl" && PHP=1
        fi
        sudo "${PORT_PREFIX}/bin/port" select --set php "${PHP_PORT}" 2>/dev/null || true
        sudo "${PORT_PREFIX}/bin/port" select --set mysql "${MARIADB_PORT}" 2>/dev/null || true
        if [[ $PHPMYADMIN == 0 ]]; then
            local pma_latest
            pma_latest=$(latest_pma_version)
            if [[ -n "$pma_latest" ]] && install_pma_tarball "$pma_latest" "$PMA_DIR"; then
                PHPMYADMIN=1
            else
                print_warn "phpMyAdmin tarball download failed"
            fi
        fi

    else
        # Install Homebrew
        install_homebrew

        printf "\n"
        print_info "Installing packages via Homebrew..."
        if [[ $INTEL_BREW_NO_BOTTLES == 1 ]]; then
            print_note "PHP compiles from source on this Mac (Intel — Homebrew ships no bottles): expect 15-30 min."
        fi
        printf "\n"

        [[ $APACHE == 0 ]] && printf 'y\n' | HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ENV_HINTS=1 brew install httpd && APACHE=1
        [[ $MARIADB == 0 ]] && { printf 'y\n' | HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ENV_HINTS=1 brew install mariadb || true; }
        [[ $PHP == 0 ]] && printf 'y\n' | HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ENV_HINTS=1 brew install php && PHP=1
        [[ $PHPMYADMIN == 0 ]] && printf 'y\n' | HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ENV_HINTS=1 brew install phpmyadmin && brew link --overwrite --force phpmyadmin 2>/dev/null && PHPMYADMIN=1

        # Refresh detection
        check_brew_path
        BREW_PREFIX=$(brew --prefix)
        detect_all

        # Linux: setcap for port 80
        if [[ "${OS_TYPE}" == "linux-gnu"* ]]; then
            if command -v httpd &>/dev/null; then
                local httpd_path
                httpd_path=$(readlink -f "$(which httpd)")
                sudo setcap 'cap_net_bind_service=+ep' "$httpd_path" 2>/dev/null && \
                    print_ok "Enabled port 80 binding for httpd (setcap)" || \
                    print_warn "Could not set port 80 capability — Apache may fail to bind port 80"
            fi
        fi
    fi

    if [[ $DOC_ROOT == "$DEFAULT_DOC_ROOT" ]]; then
        # Create phpinfo.php (before chown takes ownership from user)
        printf "<?php phpinfo(); ?>\n" > "${DOC_ROOT}/phpinfo.php"
        print_ok "Created: ${DOC_ROOT}/phpinfo.php"
    fi

    # Configure components
    configure_apache
    configure_php
    configure_mariadb

    # Restore previous databases BEFORE phpMyAdmin config — the restore replaces
    # the datadir, which would otherwise wipe the pma control DB just created.
    check_restore_data

    configure_phpmyadmin

    # PATH management
    manage_path

    # Refresh sudo credential (brew installs may have taken 5+ minutes)
    sudo -v || true

    # Start services
    printf "\n"
    local install_services_ok=1
    start_services || {
        install_services_ok=0
        print_warn "Services did not start — see the messages above"
    }

    # Detect versions post-install
    detect_all

    # Save config
    save_config "$BASE_DIR" "$APACHE_VERSION" "$MARIADB_VERSION" "$PHP_VERSION" "$PHPMYADMIN_VERSION"

    # Installation result
    if [[ $STACK == 1 && ( ${USE_PACMAN:-0} != 1 || $install_services_ok == 1 ) ]]; then
        printf "\n"
        print_ok "INSTALLATION COMPLETE!"
        printf "\n"
        printf "${CYAN}Where to put website files?${RESET} %s\n" "$DOC_ROOT"
        [[ $DOC_ROOT != "$DEFAULT_DOC_ROOT" ]] || printf "${CYAN}How to test your PHP setup?${RESET} http://localhost/phpinfo.php\n"
        printf "${CYAN}Where to access phpMyAdmin?${RESET} http://localhost/phpmyadmin\n"
        printf "${CYAN}How to log into phpMyAdmin?${RESET} Username: root | Password: [blank]\n"
        printf "\n"
        offer_dump_restore
    else
        print_err "INSTALLATION FAILED! Check the output above for errors."
    fi

    printf "\n"
    read -r -p "Press Enter to return to the dashboard..."
}

# ---- Update Command -----------------------------------------
cmd_update() {
    if [[ $STACK == 0 ]]; then
        print_err "Nothing to update — stack is not installed."
        printf "\n"
        read -r -p "Press Enter to continue..."
        return
    fi

    # Track whether the stack actually came back up. Reporting success here
    # regardless of start_services was how a failed start still ended in
    # "[ OK ] UPDATE COMPLETE!".
    # Two different failures, two different messages: components that could not be
    # upgraded (brew/port/apt said no) and the stack failing to come up afterwards.
    local update_ok=1 components_ok=1

    printf "\n${BOLD}phpup — Update Web Stack${RESET}\n\n"

    # Check for updates
    print_info "Checking for updates..."
    if [[ $USE_APT == 1 ]]; then
        apt_update_quiet
        local outdated
        outdated=$(apt list --upgradable 2>/dev/null | grep -E '^(apache2|mariadb-server|libapache2-mod-php|php)' || true)

        # Also detect when PHP has been downgraded to an older series —
        # apt list won't flag cross-series switches because the packages differ.
        local php_current php_latest
        php_current=$("$(apt_php_bin)" -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;' 2>/dev/null)

        # Find the latest STABLE PHP series (skip alpha/beta/RC previews)
        # and capture its full version string for the prompt.
        php_latest=""
        local php_latest_full="" v candidate_ver
        for v in $(apt_php_series "$PHP_MIN_SERIES" | sort -Vr); do
            candidate_ver=$(apt-cache show "php${v}-cli" 2>/dev/null | grep '^Version:' | head -1 | tr '[:upper:]' '[:lower:]')
            if [[ "$candidate_ver" != *alpha* && "$candidate_ver" != *beta* && "$candidate_ver" != *rc* && "$candidate_ver" != *preview* ]]; then
                php_latest="$v"
                php_latest_full=$(echo "$candidate_ver" | sed 's/^version: *//' | cut -d- -f1 | cut -d: -f2)
                break
            fi
        done

        if [[ -n "$php_latest" && "$php_current" != "$php_latest" ]]; then
            # Resolve full current version from the running binary
            local php_current_full
            php_current_full=$("$(apt_php_bin)" -r 'echo PHP_VERSION;' 2>/dev/null)
            local switch_msg="PHP ${php_current_full} → ${php_latest_full}"
        fi

        if [[ -z "$outdated" && -z "${switch_msg:-}" ]]; then
            print_ok "All components are up to date"
            printf "\n"
            read -r -p "Press Enter to continue..."
            return
        fi

        printf "\n${CYAN}Updates available:${RESET}\n"
        if [[ -n "${switch_msg:-}" ]]; then
            printf "  %s\n" "$switch_msg"
        fi
        if [[ -n "$outdated" ]]; then
            local fam label oldv newv cnt plural
            while IFS='|' read -r fam oldv newv cnt; do
                case "$fam" in
                    php*)            label="PHP ${fam#php}" ;;
                    apache2)         label="Apache" ;;
                    mariadb-server)  label="MariaDB" ;;
                    php-mod)         label="Apache PHP module" ;;
                    *)               label="$fam" ;;
                esac
                plural="packages"
                [[ "$cnt" == "1" ]] && plural="package"
                printf "  ${BOLD}%-11s${RESET} %-8s → %-8s (%s %s)\n" "$label" "$oldv" "$newv" "$cnt" "$plural"
            done < <(summarize_apt_outdated "$outdated")
        fi
        printf "\n"

        printf "${BOLD}Apply these updates? [y/N]:${RESET} "
        read -r confirm
        if [[ "$confirm" != "y" && "$confirm" != "Y" && "$confirm" != "yes" && "$confirm" != "Yes" ]]; then
            print_info "Update cancelled."
            printf "\n"
            read -r -p "Press Enter to continue..."
            return
        fi

        stop_services
        printf "\n"
        print_info "Upgrading packages via apt..."
        print_info "This can take a minute or two while packages download and install."

        # If PHP is on an older series, install the versioned packages for the
        # latest series, then switch CLI + FPM + Apache to it.
        if [[ -n "$php_latest" && "$php_current" != "$php_latest" ]]; then
            print_info "Upgrading PHP ${php_current} → ${php_latest}..."
            install_php_version_apt "$php_latest"
            configure_php_apt
            switch_fpm_apt "$php_latest"
        fi
        # Noninteractive for the same reason the install and remove paths are: a
        # dpkg conffile prompt on php.ini or httpd.conf blocks an unattended run
        # and swallows whatever is queued on stdin.
        if ! sudo DEBIAN_FRONTEND=noninteractive apt upgrade -y apache2 mariadb-server $(php_active_pkgs); then
            print_err "apt upgrade failed — the components above were NOT updated"
            components_ok=0
        fi

        # Check for newer phpMyAdmin tarball
        local pma_latest
        pma_latest=$(latest_pma_version)
        if [[ -n "$pma_latest" && "$PHPMYADMIN_VERSION" != "$pma_latest" ]]; then
            printf "\n${CYAN}phpMyAdmin ${pma_latest} available (installed: ${PHPMYADMIN_VERSION})${RESET}\n"
            printf "${BOLD}Upgrade phpMyAdmin? [Y/n]:${RESET} "
            read -r pma_upgrade
            if [[ "$pma_upgrade" != "n" && "$pma_upgrade" != "N" ]]; then
                install_pma_tarball "$pma_latest" /usr/share/phpmyadmin || print_warn "phpMyAdmin tarball upgrade failed"
            fi
        fi

        configure_apache
        configure_php
        start_services || update_ok=0
        # PMA config touches MariaDB (pma control user) — run it once the DB is
        # up so password alignment can't fail silently.
        configure_phpmyadmin
    elif [[ ${USE_PACMAN:-0} == 1 ]]; then
        # Use checkupdates (from pacman-contrib) when available so we never sync
        # /var/lib/pacman/sync without upgrading (partial upgrades break Arch).
        local all_updates="" outdated=""
        if command -v checkupdates &>/dev/null; then
            all_updates=$(checkupdates 2>/dev/null || true)
        else
            all_updates=$(pacman -Qu 2>/dev/null || true)
        fi
        outdated=$(printf '%s\n' "$all_updates" | grep -E '^(apache|mariadb|mariadb-lts|php(-[^ ]+)?|phpmyadmin) ' || true)

        # Check for newer phpMyAdmin tarball
        local pma_latest="" pma_update_msg=""
        if [[ "$(pma_path)" == /usr/share/phpmyadmin && -f /usr/share/phpmyadmin/phpup-version.txt ]]; then
            pma_latest=$(latest_pma_version)
        fi
        if [[ -n "$pma_latest" && -n "$PHPMYADMIN_VERSION" && "$PHPMYADMIN_VERSION" != "$pma_latest" ]]; then
            pma_update_msg="phpMyAdmin ${PHPMYADMIN_VERSION} → ${pma_latest}"
        fi

        if [[ -z "$outdated" && -z "$pma_update_msg" ]]; then
            print_ok "All stack components are up to date"
            printf "\n"
            read -r -p "Press Enter to continue..."
            return
        fi

        printf "\n${CYAN}Updates available:${RESET}\n"
        if [[ -n "$outdated" ]]; then
            local fam label oldv newv cnt plural
            while IFS='|' read -r fam oldv newv cnt; do
                case "$fam" in
                    apache)      label="Apache" ;;
                    mariadb)     label="MariaDB" ;;
                    php-legacy)  label="PHP legacy" ;;
                    php)         label="PHP" ;;
                    phpmyadmin)  label="phpMyAdmin" ;;
                    *)           label="$fam" ;;
                esac
                plural="packages"
                [[ "$cnt" == "1" ]] && plural="package"
                printf "  ${BOLD}%-11s${RESET} %-8s → %-8s (%s %s)\n" "$label" "$oldv" "$newv" "$cnt" "$plural"
            done < <(summarize_pacman_outdated "$outdated")
        fi
        [[ -n "$pma_update_msg" ]] && printf "  %s\n" "$pma_update_msg"
        if [[ -n "$outdated" ]]; then
            printf "\n"
            print_note "Arch/Omarchy is rolling-release: applying package updates runs a full system upgrade (pacman -Syu) so shared libraries stay in sync."
        fi
        printf "\n"

        if [[ -n "$outdated" ]]; then
            printf "${BOLD}Apply these updates and run a full system upgrade (pacman -Syu)? [y/N]:${RESET} "
        else
            printf "${BOLD}Apply these updates? [y/N]:${RESET} "
        fi
        read -r confirm
        if [[ "$confirm" != "y" && "$confirm" != "Y" && "$confirm" != "yes" && "$confirm" != "Yes" ]]; then
            print_info "Update cancelled."
            printf "\n"
            read -r -p "Press Enter to continue..."
            return
        fi

        stop_services
        warn_foreign_ports
        printf "\n"

        if [[ -n "$outdated" ]]; then
            print_info "Upgrading packages via pacman..."
            if ! pacman_sysupgrade; then
                print_err "pacman upgrade failed — the components above were NOT updated"
                components_ok=0
            fi
        fi

        if [[ -n "$pma_update_msg" ]]; then
            install_pma_tarball "$pma_latest" /usr/share/phpmyadmin || {
                print_warn "phpMyAdmin tarball upgrade failed"
                components_ok=0
            }
        fi

        detect_all
        configure_apache
        configure_php
        start_services || update_ok=0
        if is_service_running mariadb; then
            configure_phpmyadmin
        else
            print_warn "Skipped the phpMyAdmin setup — MariaDB is not running"
        fi
    elif [[ $USE_PORTS == 1 ]]; then
        print_info "Updating ports tree (port selfupdate)..."
        print_info "This can take a minute or two — the ports tree is a large download."
        # Stream live so the user sees progress (no | tail buffering) —
        # $? captures port's real exit status directly.
        sudo "${PORT_PREFIX}/bin/port" selfupdate 2>&1
        local selfupdate_status=$?
        if [[ $selfupdate_status -ne 0 ]]; then
            # Non-fatal: the gates below are self-correcting, but be honest
            print_warn "port selfupdate failed (exit ${selfupdate_status}) — continuing with the current ports tree"
        fi

        # MacPorts has two kinds of update: patch bumps of what is INSTALLED
        # (`port outdated`) and a move to a newer SERIES, which `port upgrade`
        # never performs because the port name changes with the series
        # (php85 → php86, mariadb-12.3 → mariadb-13.1). Without the second,
        # the stack freezes on whatever series was newest at install time.
        local outdated latest_php_port latest_mariadb_port php_move mariadb_move
        outdated=$("${PORT_PREFIX}/bin/port" outdated 2>/dev/null | grep -E "apache2|php[0-9]+|mariadb" || true)
        latest_php_port=$(ports_latest_php)
        latest_mariadb_port=$(ports_latest_mariadb)
        php_move=""
        mariadb_move=""
        ports_is_newer "$latest_php_port" "$PHP_PORT" && php_move="$latest_php_port"
        ports_is_newer "$latest_mariadb_port" "$MARIADB_PORT" && mariadb_move="$latest_mariadb_port"

        if [[ -z "$outdated" && -z "$php_move" && -z "$mariadb_move" ]]; then
            print_ok "All stack components are up to date"
            print_info "PHP ${PHP_PORT}, MariaDB ${MARIADB_PORT} — the newest series in the ports tree"
            printf "\n"
            read -r -p "Press Enter to continue..."
            return
        fi
        printf "\n${CYAN}Updates available:${RESET}\n"
        [[ -n "$outdated" ]] && printf "%s\n" "$outdated"
        [[ -n "$php_move" ]] && printf "  ${BOLD}PHP${RESET}      %s → %s (newer series)\n" "$PHP_PORT" "$php_move"
        [[ -n "$mariadb_move" ]] && printf "  ${BOLD}MariaDB${RESET}  %s → %s (newer series — databases are dumped and restored)\n" "$MARIADB_PORT" "$mariadb_move"
        printf "\n"
        printf "${BOLD}Apply these updates? [y/N]:${RESET} "
        read -r confirm
        [[ "$confirm" != "y" && "$confirm" != "Y" && "$confirm" != "yes" ]] && { print_info "Update cancelled."; printf "\n"; read -r -p "Press Enter to continue..."; return; }

        stop_services
        warn_foreign_ports

        if [[ -n "$outdated" ]]; then
            printf "\n"; print_info "Upgrading packages via MacPorts..."
            print_info "This can take several minutes — upgraded ports may recompile from source."
            # N1: stream live so the user sees progress — $? captures port's real
            # exit status so a failed upgrade is never reported as "UPDATE COMPLETE!"
            sudo "${PORT_PREFIX}/bin/port" upgrade outdated 2>&1
            local upgrade_status=$?
            if [[ $upgrade_status -ne 0 ]]; then
                print_err "port upgrade failed (exit ${upgrade_status}) — no updates were applied"
                printf "\n"
                read -r -p "Press Enter to return to the dashboard..."
                return
            fi
        fi

        # Series moves run last, MariaDB first: the PHP move re-points Apache and
        # should find the new server already serving. A failed MariaDB move stops
        # the PHP move rather than leaving the stack half-updated.
        local series_ok=1
        if [[ -n "$mariadb_move" ]]; then
            ports_move_mariadb "$mariadb_move" || series_ok=0
        fi
        if [[ -n "$php_move" && $series_ok -eq 1 ]]; then
            ports_move_php "$php_move" || series_ok=0
        fi
        [[ $series_ok -eq 0 ]] && components_ok=0

        # phpMyAdmin tarball upgrade (same as apt branch)
        local pma_latest
        pma_latest=$(latest_pma_version)
        if [[ -n "$pma_latest" && "$PHPMYADMIN_VERSION" != "$pma_latest" ]]; then
            printf "\n${CYAN}phpMyAdmin ${pma_latest} available (installed: ${PHPMYADMIN_VERSION})${RESET}\n"
            printf "${BOLD}Upgrade phpMyAdmin? [Y/n]:${RESET} "
            read -r pma_upgrade
            [[ "$pma_upgrade" != "n" && "$pma_upgrade" != "N" ]] && install_pma_tarball "$pma_latest" "$PMA_DIR" || print_warn "phpMyAdmin upgrade failed"
        fi
        detect_all
        configure_apache; configure_php
        start_services || update_ok=0
        configure_phpmyadmin

    else
        brew update &>/dev/null
        # Detect the ACTIVE PHP formula — meta 'php' or a versioned php@X.Y
        # (after a fu switch, the versioned formula is the one linked into
        # the prefix; update THAT, not the unlinked meta).
        local active_php
        active_php=$(brew_active_php)
        # Brew keeps its NEWEST line as the meta 'php' formula; php@X.Y are the
        # pinned OLDER lines. If this stack sits on an older line, u offers the
        # move up — the way the apt branch offers a cross-series PHP upgrade.
        # The meta keg's own CLI is the yardstick; never bare `php` from PATH.
        local php_target="" switch_msg="" active_full="" target_full="" active_line target_line
        if [[ "$active_php" != "php" && -x "${BREW_PREFIX}/opt/php/bin/php" ]]; then
            active_line="${active_php#php@}"
            target_line=$("${BREW_PREFIX}/opt/php/bin/php" -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;' 2>/dev/null)
            if [[ -n "$target_line" && "$target_line" != "$active_line" ]] && \
               [[ "$(printf '%s\n%s\n' "$active_line" "$target_line" | sort -V | tail -1)" == "$target_line" ]]; then
                php_target="php"
                active_full=$("${BREW_PREFIX}/opt/${active_php}/bin/php" -r 'echo PHP_VERSION;' 2>/dev/null)
                target_full=$("${BREW_PREFIX}/opt/php/bin/php" -r 'echo PHP_VERSION;' 2>/dev/null)
                # Prefer brew's advertised stable version — u upgrades the meta
                # keg, so that is what this run actually leaves behind.
                local _avail
                _avail=$(brew_stable_version php)
                [[ -n "$_avail" ]] && target_full="$_avail"
                switch_msg="PHP ${active_full:-$active_line} → ${target_full:-$target_line} (moves onto the newest line)"
            fi
        fi
        local outdated
        if [[ -n "$php_target" ]]; then
            # Switching lines — the outgoing formula is deliberately left at its
            # current patch (see the upgrade below), so do not advertise its
            # patch update here either.
            outdated=$(brew_outdated_lines httpd mariadb phpmyadmin "$php_target")
        else
            outdated=$(brew_outdated_lines httpd mariadb "$active_php" phpmyadmin)
        fi

        if [[ -z "$outdated" && -z "$switch_msg" ]]; then
            print_ok "All stack components are up to date"
            local cur_ver
            cur_ver=$("${BREW_PREFIX}/opt/${active_php}/bin/php" -r 'echo PHP_VERSION;' 2>/dev/null)
            [[ -z "$cur_ver" ]] && cur_ver="$PHP_VERSION"
            print_info "PHP ${cur_ver} (${active_php}) is up to date within its version line"
            printf "\n"
            read -r -p "Press Enter to continue..."
            return
        fi

        printf "\n${CYAN}Updates available:${RESET}\n"
        [[ -n "$switch_msg" ]] && printf "  %s\n" "$switch_msg"
        [[ -n "$outdated" ]] && printf "%s\n" "$outdated"
        if [[ -n "$php_target" ]]; then
            print_info "u will relink the 'php' formula and re-point Apache's PHP module at it."
        fi
        if [[ $INTEL_BREW_NO_BOTTLES == 1 ]] && { [[ -n "$php_target" ]] || [[ "$outdated" == *php* ]]; }; then
            print_note "PHP compiles from source on this Mac (Intel — Homebrew ships no bottles): expect 15-30 min."
        fi
        printf "\n"

        printf "${BOLD}Apply these updates? [y/N]:${RESET} "
        read -r confirm
        if [[ "$confirm" != "y" && "$confirm" != "Y" && "$confirm" != "yes" && "$confirm" != "Yes" ]]; then
            print_info "Update cancelled."
            printf "\n"
            read -r -p "Press Enter to continue..."
            return
        fi

        stop_services
        warn_foreign_ports
        printf "\n"
        if [[ -n "$php_target" ]]; then
            print_info "Moving PHP onto the newest line (${target_full})..."
            local _phpf
            for _phpf in $(brew_php_lines); do
                brew unlink "$_phpf" 2>/dev/null || true
            done
        fi
        print_info "Upgrading packages via Homebrew..."
        local brew_status=0
        if [[ -n "$php_target" ]]; then
            # Switching lines: leave the OUTGOING formula alone. Upgrading it
            # would be a wasted source build — 15-30 min wherever brew has no
            # bottles, which is now every Intel Mac — and it stays installed so
            # fu can switch back to it.
            HOMEBREW_NO_AUTO_UPDATE=1 printf 'y\n' | brew upgrade httpd mariadb phpmyadmin "$php_target" || brew_status=$?
        else
            HOMEBREW_NO_AUTO_UPDATE=1 printf 'y\n' | brew upgrade httpd mariadb "$active_php" phpmyadmin || brew_status=$?
        fi
        if [[ $brew_status -ne 0 ]]; then
            # brew can fail hard — a dependency that refuses to build ("requires
            # full Xcode", "arm64 required") — and the formulas above never move.
            # Reporting that as "packages updated" is a lie the dashboard repeated.
            print_err "brew upgrade failed (exit ${brew_status}) — the components above were NOT updated"
            if [[ ${INTEL_BREW_NO_BOTTLES:-0} == 1 ]]; then
                print_note "Homebrew no longer builds bottles for Intel macOS, and newer formulas"
                print_note "can demand dependencies that refuse to build there (a JDK needing arm64)."
                print_note "MacPorts still ships Intel binaries — re-run the installer and choose ports."
            fi
            components_ok=0
        fi
        if [[ -n "$php_target" ]]; then
            # configure_apache below re-points Apache's php_module at it, so the
            # served, reported and managed PHP stay the same version.
            HOMEBREW_NO_AUTO_UPDATE=1 brew link --overwrite --force "$php_target" 2>&1 \
                || print_warn "Could not relink ${php_target} — PHP may still be on ${active_php}"
        fi
        detect_all
        configure_apache
        configure_php
        start_services || update_ok=0
        # phpMyAdmin's config writes to the pma database, so it needs the DATABASE,
        # not a healthy overall update: gate on the service itself.
        if is_service_running mariadb; then
            configure_phpmyadmin
        else
            print_warn "Skipped the phpMyAdmin setup — MariaDB is not running, so it would write to the wrong server"
        fi
    fi

    # Save new versions
    detect_all
    save_config "$BASE_DIR" "$APACHE_VERSION" "$MARIADB_VERSION" "$PHP_VERSION" "$PHPMYADMIN_VERSION"

    # Clean up stale upgrade backup (MariaDB data snapshot left by a prior fu upgrade)
    local stale_backup="${BASE_DIR}/data_backup_pre_upgrade"
    [[ -d "$stale_backup" ]] && sudo rm -rf "$stale_backup" 2>/dev/null || true

    print_update_summary "${update_ok:-1}" "${components_ok:-1}"
    [[ "${update_ok:-1}" == 1 ]] && offer_dump_restore
    printf "\n"
    read -r -p "Press Enter to return to the dashboard..."
}

# ---- Backup Command -----------------------------------------
# The ACTIVE backend's own client tools. Taking a dump with a neighbour stack's
# binary is how you dump the wrong server and restore it somewhere it does not
# belong, so these are pinned the same way the service checks are.
backup_bin() {
    local which="$1" d
    case "$which" in
        mysql)
            if [[ $USE_APT == 1 || ${USE_PACMAN:-0} == 1 ]]; then
                command -v mariadb || command -v mysql
            elif [[ $USE_PORTS == 1 ]]; then
                printf '%s' "${PORT_PREFIX}/bin/mysql"
            else
                printf '%s' "${BREW_PREFIX}/bin/mysql"
            fi
            ;;
        dump)
            if [[ $USE_APT == 1 || ${USE_PACMAN:-0} == 1 ]]; then
                command -v mariadb-dump || command -v mysqldump
                return
            fi
            if [[ $USE_PORTS == 1 ]]; then
                d="${PORT_PREFIX}/lib/${MARIADB_PORT}/bin/mariadb-dump"
                [[ -x "$d" ]] || d="${PORT_PREFIX}/bin/mariadb-dump"
            else
                d="${BREW_PREFIX}/opt/mariadb/bin/mariadb-dump"
                [[ -x "$d" ]] || d="${BREW_PREFIX}/bin/mariadb-dump"
            fi
            printf '%s' "$d"
            ;;
        *) return 1 ;;
    esac
}

# One file you can carry to another MariaDB series or another backend: the
# The dashboard pauses at the end of a backup; the CLI verb must not, so the same
# code serves both. BACKUP_NO_PAUSE is set by cmd_cli_backup only.
backup_pause() {
    [[ ${BACKUP_NO_PAUSE:-0} == 1 ]] && return 0
    printf "\n"; read -r -p "Press Enter to continue..."
}

# application databases as data, and the users as CREATE USER/GRANT statements
# rather than raw mysql.global_priv rows, which do not survive a version jump.
cmd_backup() {
    if [[ $MARIADB == 0 ]]; then
        print_warn "MariaDB is not installed — there is nothing to back up"
        BACKUP_ERROR="MariaDB is not installed — there is nothing to back up"
        backup_pause; return 0
    fi
    if ! is_service_running mariadb; then
        print_err "MariaDB is not running — start the stack first (S), then run the backup again"
        BACKUP_ERROR="MariaDB is not running — start the stack first (S), then run the backup again"
        backup_pause; return 1
    fi

    local mysql_bin dump_bin
    mysql_bin=$(backup_bin mysql)
    dump_bin=$(backup_bin dump)
    if [[ -z "$mysql_bin" || ! -x "$mysql_bin" ]]; then
        print_err "Cannot find the mysql client for this stack — backup cancelled"
        BACKUP_ERROR="Cannot find the mysql client for this stack — backup cancelled"
        backup_pause; return 1
    fi
    if [[ -z "$dump_bin" || ! -x "$dump_bin" ]]; then
        print_err "Cannot find mariadb-dump for this stack — backup cancelled"
        BACKUP_ERROR="Cannot find mariadb-dump for this stack — backup cancelled"
        backup_pause; return 1
    fi

    local dir ts out dbs
    dir="${BASE_DIR}/dumps"
    if ! mkdir -p "$dir" 2>/dev/null; then
        print_err "Cannot create ${dir} — backup cancelled"
        BACKUP_ERROR="Cannot create ${dir} — backup cancelled"
        backup_pause; return 1
    fi
    ts=$(date +%Y%m%d-%H%M%S)
    out="${dir}/phpup-backup-${MARIADB_VERSION}-${ts}.sql"

    dbs=$("$mysql_bin" -u root -N -e "SHOW DATABASES" 2>/dev/null \
        | grep -vE '^(information_schema|performance_schema|mysql|sys)$' || true)

    print_info "Backing up to ${out}"
    # No array for the database list: macOS ships bash 3.2, where an empty array
    # can expand to an empty argument and make mariadb-dump read "" as a schema.
    local dump_ok=1
    if [[ -n "$dbs" ]]; then
        # shellcheck disable=SC2086
        "$dump_bin" -u root --system=users --single-transaction --routines --events --triggers \
            --databases $dbs > "$out" 2>"${dir}/.backup.err" || dump_ok=0
    else
        "$dump_bin" -u root --system=users --single-transaction --routines --events --triggers \
            > "$out" 2>"${dir}/.backup.err" || dump_ok=0
    fi
    if [[ $dump_ok -eq 0 ]]; then
        print_err "Backup failed:"
        BACKUP_ERROR="Backup failed:"
        sed -n '1,5p' "${dir}/.backup.err" 2>/dev/null | sed 's/^/        /'
        rm -f "$out"
        backup_pause; return 1
    fi
    rm -f "${dir}/.backup.err"

    local bytes db_count user_count grant_count
    bytes=$(wc -c < "$out" 2>/dev/null | tr -d ' ')
    db_count=$(grep -c '^CREATE DATABASE' "$out" 2>/dev/null || true)
    user_count=$(grep -c '^CREATE USER' "$out" 2>/dev/null || true)
    grant_count=$(grep -c '^GRANT ' "$out" 2>/dev/null || true)
    [[ -z "$bytes" ]] && bytes=0

    if [[ "$bytes" -lt 512 ]]; then
        print_err "The dump is only ${bytes} bytes — treating it as failed and removing it"
        BACKUP_ERROR="The dump is only ${bytes} bytes — treating it as failed and removing it"
        rm -f "$out"
        backup_pause; return 1
    fi

    BACKUP_FILE="${out}"
    BACKUP_DBS="${db_count:-0}"
    BACKUP_USERS="${user_count:-0}"
    BACKUP_GRANTS="${grant_count:-0}"
    BACKUP_BYTES="${bytes}"

    print_ok "Backup written: ${out}"
    printf "        %s databases, %s users, %s grants, %s\n" \
        "${db_count:-0}" "${user_count:-0}" "${grant_count:-0}" "$(du -h "$out" 2>/dev/null | awk '{print $1}')"
    [[ "${db_count:-0}" -eq 0 ]] && print_note "No user databases were found — the file holds the user grants only"
    print_note "Users are stored as CREATE USER/GRANT statements, so this file restores into another MariaDB series"
    print_info "Restore with:  $(basename "$mysql_bin") -u root < ${out}"
    backup_pause
}

# `phpup backup` — the same dump as B, without the dashboard's pause. The payload
# goes to fd3 in JSON mode; the human progress lines already go to stderr.
cli_backup_fail() {  # <exit-code> <code-string> <message>
    if [[ $CLI_JSON == 1 ]]; then
        printf '{"schema":1,"ok":false,"code":"%s","error":%s}\n' "$2" "$(jstr "$3")" >&3
    elif [[ $CLI_QUIET == 0 ]]; then
        printf 'phpup: %s\n' "$3" >&2
    fi
    CLI_EXIT="$1"
}

cmd_cli_backup() {
    if [[ $MARIADB == 0 ]]; then
        cli_backup_fail 3 not_installed "MariaDB is not installed"
        return
    fi
    if ! is_service_running mariadb; then
        cli_backup_fail 1 action_failed "MariaDB is not running"
        return
    fi

    BACKUP_NO_PAUSE=1
    BACKUP_FILE=""
    BACKUP_ERROR=""
    if [[ $CLI_QUIET == 1 ]]; then
        cmd_backup >/dev/null 2>&1
    else
        cmd_backup
    fi
    if [[ $? -ne 0 ]]; then
        cli_backup_fail 1 action_failed "${BACKUP_ERROR:-the dump did not complete}"
        return
    fi

    if [[ $CLI_JSON == 1 ]]; then
        printf '{"schema":1,"ok":true,"file":%s,"mariadb_version":%s,"databases":%s,"users":%s,"grants":%s,"bytes":%s}\n' \
            "$(jstr "$BACKUP_FILE")" "$(jstr "${MARIADB_VERSION:-}")" \
            "${BACKUP_DBS:-0}" "${BACKUP_USERS:-0}" "${BACKUP_GRANTS:-0}" "${BACKUP_BYTES:-0}" >&3
    else
        # The path is the payload even without --json: fd3 is the real stdout, so
        # f=$(phpup backup) works and --quiet still answers with just the path.
        printf '%s\n' "$BACKUP_FILE" >&3
    fi
    CLI_EXIT=0
}

# ---- Restore -------------------------------------------------
# Hidden on purpose: it replaces live databases, so it never appears in `help`
# or the dashboard. It also never picks a file on its own — the newest dump is
# usually the one just taken, which is the worst thing to restore by accident.
restore_dumps() {   # newest first, one path per line
    ls -1t "${BASE_DIR}/dumps"/*.sql 2>/dev/null
}

restore_targets() {  # <file> -> one line per thing the file changes
    local f="$1" line
    grep -E '^CREATE DATABASE|^CREATE TABLE|^CREATE USER' "$f" 2>/dev/null | while IFS= read -r line; do
        case "$line" in
            "CREATE DATABASE"*) printf 'database  %s\n' "$(printf '%s' "$line" | sed 's/.*`\([^`]*\)`.*/\1/')" ;;
            "CREATE TABLE"*)    printf 'table     %s\n' "$(printf '%s' "$line" | sed 's/.*`\([^`]*\)`.*/\1/')" ;;
            "CREATE USER"*)     printf 'account   %s\n' "$(printf '%s' "$line" | sed 's/^CREATE USER //; s/ .*//')" ;;
        esac
    done
}

restore_pick() {    # <target> -> absolute path, 0 on success
    local target="$1" f n=0
    if [[ "$target" =~ ^[0-9]+$ ]]; then
        while IFS= read -r f; do
            n=$((n+1))
            if [[ $n -eq $target ]]; then printf '%s' "$f"; return 0; fi
        done < <(restore_dumps)
        return 1
    fi
    # A name, or a path: only ever a file that lives in this dumps directory.
    f="${BASE_DIR}/dumps/$(basename "$target")"
    [[ -s "$f" ]] && { printf '%s' "$f"; return 0; }
    return 1
}

restore_list_json() {
    local f first=1
    printf '{"schema":1,"ok":true,"dumps":['
    while IFS= read -r f; do
        [[ $first == 1 ]] || printf ','
        first=0
        printf '{"file":%s,"date":"%s","databases":%s,"users":%s,"bytes":%s}' \
            "$(jstr "$f")" "$(dump_when "$f")" \
            "$(grep -c '^CREATE DATABASE' "$f" 2>/dev/null || true)" \
            "$(grep -c '^CREATE USER' "$f" 2>/dev/null || true)" \
            "$(wc -c < "$f" 2>/dev/null | tr -d ' ')"
    done < <(restore_dumps)
    printf ']}\n'
}

restore_list_human() {
    local f n=0
    if [[ -z "$(restore_dumps)" ]]; then
        print_warn "No backups in ${BASE_DIR}/dumps — press B (or run 'phpup backup') first"
        return 1
    fi
    printf "\n%s\n" "Backups in ${BASE_DIR}/dumps (newest first):"
    printf "  %-3s %-11s %-8s %-42s %s\n" "#" "DATE" "SIZE" "FILE" "CONTENTS"
    while IFS= read -r f; do
        n=$((n+1))
        printf "  %-3s %-11s %-8s %-42s %s\n" "$n" "$(dump_when "$f")" \
            "$(du -h "$f" 2>/dev/null | awk '{print $1}')" "$(basename "$f")" "$(dump_counts "$f")"
    done < <(restore_dumps)
    printf "\n%s\n" "  phpup restore <#> <file name>   restore one of these"
    printf "%s\n\n" "  phpup restore <#> --dry-run     show what it would change"
}

cmd_cli_restore() {
    local target="${CLI_RESTORE_TARGET:-}" f

    if [[ -z "$target" ]]; then
        if [[ $CLI_JSON == 1 ]]; then
            restore_list_json >&3
        else
            restore_list_human
        fi
        CLI_EXIT=0
        return
    fi

    if [[ $MARIADB == 0 ]]; then
        cli_backup_fail 3 not_installed "MariaDB is not installed"
        return
    fi
    if ! f=$(restore_pick "$target"); then
        [[ $CLI_JSON == 1 ]] && printf '{"schema":1,"ok":false,"code":"no_such_file","error":%s}\n' "$(jstr "no dump matches: ${target}")" >&3 \
            || print_err "No backup matches '${target}' — run 'phpup restore' to see the list"
        CLI_EXIT=2
        return
    fi

    if [[ $CLI_DRY == 1 ]]; then
        local dbs tables users
        dbs=$(grep -c '^CREATE DATABASE' "$f" 2>/dev/null || true)
        tables=$(grep -c '^CREATE TABLE' "$f" 2>/dev/null || true)
        users=$(grep -c '^CREATE USER' "$f" 2>/dev/null || true)
        if [[ $CLI_JSON == 1 ]]; then
            printf '{"schema":1,"ok":true,"dry_run":true,"file":%s,"databases":%s,"tables":%s,"users":%s}\n' \
                "$(jstr "$f")" "${dbs:-0}" "${tables:-0}" "${users:-0}" >&3
        else
            printf "\n%s\n" "Would restore $(basename "$f") ($(dump_when "$f")):"
            restore_targets "$f" | sed 's/^/  /'
            printf "\n%s\n\n" "  ${dbs:-0} databases, ${tables:-0} tables, ${users:-0} accounts. Nothing changed."
        fi
        CLI_EXIT=0
        return
    fi

    if ! is_service_running mariadb; then
        cli_backup_fail 1 action_failed "MariaDB is not running"
        return
    fi

    # Restoring replaces what is there now, so a copy is taken first. If that
    # copy cannot be made, nothing is restored.
    local safety
    BACKUP_NO_PAUSE=1
    BACKUP_FILE=""
    if [[ $CLI_QUIET == 1 ]]; then
        cmd_backup >/dev/null 2>&1
    else
        print_info "Taking a safety copy before restoring..."
        cmd_backup
    fi
    safety="$BACKUP_FILE"
    if [[ -z "$safety" || ! -s "$safety" ]]; then
        cli_backup_fail 1 action_failed "could not take a safety copy — nothing was restored"
        return
    fi

    # Always asked, including in --json and --quiet: a restore that skips the
    # question is a one-flag way to overwrite live data by accident.
    printf "\n%s\n" "About to restore $(basename "$f") into this stack."
    printf "%s\n" "It replaces the databases it contains. Safety copy: $(basename "$safety")"
    local ans
    read -r -p "Type yes to continue: " ans
    if [[ "$ans" != "yes" ]]; then
        print_info "Cancelled — nothing was changed"
        CLI_EXIT=1
        return
    fi

    local mysql_bin
    mysql_bin=$(backup_bin mysql)
    if ! sed 's/^CREATE USER /CREATE USER IF NOT EXISTS /' "$f" | "$mysql_bin" -u root 2>"${BASE_DIR}/dumps/.restore.err"; then
        local msg
        msg=$(sed -n '1,3p' "${BASE_DIR}/dumps/.restore.err" 2>/dev/null | tr '\n' ' ')
        rm -f "${BASE_DIR}/dumps/.restore.err"
        [[ $CLI_JSON == 1 ]] && printf '{"schema":1,"ok":false,"code":"action_failed","file":%s,"error":%s}\n' "$(jstr "$f")" "$(jstr "${msg:-restore failed}")" >&3 \
            || print_err "Restore failed: ${msg:-see the output above} — the safety copy is at ${safety}"
        CLI_EXIT=1
        return
    fi
    rm -f "${BASE_DIR}/dumps/.restore.err"

    if [[ $CLI_JSON == 1 ]]; then
        printf '{"schema":1,"ok":true,"file":%s,"safety_copy":%s,"databases":%s,"users":%s}\n' \
            "$(jstr "$f")" "$(jstr "$safety")" \
            "$(grep -c '^CREATE DATABASE' "$f" 2>/dev/null || true)" \
            "$(grep -c '^CREATE USER' "$f" 2>/dev/null || true)" >&3
    else
        print_ok "Restored $(basename "$f")"
        printf "%s\n" "        Safety copy: ${safety}"
        printf "%s\n" "$f" >&3
    fi
    CLI_EXIT=0
}

# ---- Restore Offer ------------------------------------------
# The step people skip when they move between backends: the new stack has its own
# data directory, so their databases are not in it until someone restores them.
# Offered once per file, after a stack comes up, and never for a dump that this
# stack made itself (that would just be its own data read back).
dump_when() {   # <file> -> 28/11/2026, from the timestamp in the file name
    local stamp
    stamp=$(printf '%s' "$1" | sed -n 's/.*-\([0-9]\{8\}\)-[0-9]\{6\}\.sql$/\1/p')
    [[ -n "$stamp" ]] || return 0
    printf '%s/%s/%s' "${stamp:6:2}" "${stamp:4:2}" "${stamp:0:4}"
}

dump_counts() {  # <file> -> "3 databases, 4 users"
    local dbs users
    dbs=$(grep -c '^CREATE DATABASE' "$1" 2>/dev/null || true)
    users=$(grep -c '^CREATE USER' "$1" 2>/dev/null || true)
    printf '%s databases, %s users' "${dbs:-0}" "${users:-0}"
}

offer_dump_restore() {
    [[ $MARIADB == 1 ]] || return 0
    local dir="${BASE_DIR}/dumps"
    [[ -d "$dir" ]] || return 0
    is_service_running mariadb || return 0

    local f handled
    handled="${dir}/.handled"
    f=$(ls -t "$dir"/phpup-backup-*.sql 2>/dev/null | head -1)
    [[ -n "$f" && -s "$f" ]] || return 0
    # A dump carrying this stack's own version is its own data; nothing to offer.
    case "$(basename "$f")" in *-"${MARIADB_VERSION}"-*) return 0 ;; esac
    grep -qxF "$f" "$handled" 2>/dev/null && return 0

    local ans
    printf "\n"
    print_info "Found a backup from another stack: $(basename "$f")"
    printf "        %s, %s\n" "$(dump_counts "$f")" "$(dump_when "$f")"
    read -r -p "        Restore it into this stack? [y/N]: " ans
    case "$ans" in
        [yY]*)
            local mysql_bin
            mysql_bin=$(backup_bin mysql)
            printf "\n"
            # Same transform as a series move: the new datadir already holds the
            # default accounts, and a plain CREATE USER aborts the whole restore.
            if sed 's/^CREATE USER /CREATE USER IF NOT EXISTS /' "$f" | "$mysql_bin" -u root; then
                print_ok "Restored $(basename "$f")"
                # Recorded either way: restoring the same file twice is pointless,
                # and asking again on every update is nagging.
                printf '%s\n' "$f" >> "$handled" 2>/dev/null || true
            else
                print_err "Restore failed — the file is untouched at ${f}"
            fi
            ;;
        *)
            printf '%s\n' "$f" >> "$handled" 2>/dev/null || true
            print_info "Left it alone. The file stays at ${f}"
            ;;
    esac
}

# ---- Delete Command -----------------------------------------
cmd_delete() {
    if [[ $STACK == 0 ]]; then
        print_err "Nothing to delete — stack is not installed."
        printf "\n"
        read -r -p "Press Enter to continue..."
        return
    fi

    printf "\n"
    printf "${RED}THIS WILL BE DELETED:${RESET}\n"
    printf "${RED}- Apache, MariaDB, PHP, and phpMyAdmin.${RESET}\n"
    printf "${RED}- Services, logs, and runtime state.${RESET}\n\n"
    printf "${GREEN}THIS WILL NOT BE DELETED:${RESET}\n"
    printf "${GREEN}- Your website files in %s${RESET}\n" "$DOC_ROOT"
    printf "${GREEN}- Your MariaDB databases (backed up to %s)${RESET}\n" "$DATA_BACKUP_DIR"
    if [[ $USE_PORTS == 1 ]]; then
        printf "${GREEN}- Your config files (kept in /opt/local/etc — restored on reinstall)${RESET}\n"
    else
        printf "${GREEN}- Your config files (kept in /etc — restored on reinstall)${RESET}\n"
    fi
    printf "\n"
    printf "${BOLD}Type DELETE to confirm:${RESET} "
    read -r confirm_delete

    if [[ "$confirm_delete" != "DELETE" ]]; then
        printf "\n"
        print_ok "Nothing was deleted."
        printf "\n"
        read -r -p "Press Enter to continue..."
        return
    fi

    printf "\n"

    # Stop services
    stop_services
    print_ok "Stopped all services"

    # Backup MariaDB data
    local mariadb_data
    if [[ $USE_APT == 1 || ${USE_PACMAN:-0} == 1 ]]; then
        mariadb_data="/var/lib/mysql"
    elif [[ $USE_PORTS == 1 ]]; then
        mariadb_data="${PORT_PREFIX}/var/db/${MARIADB_PORT}"
    else
        mariadb_data="${BREW_PREFIX}/var/mysql"
    fi

    local has_mariadb_data=0
    if [[ $USE_APT == 1 || ${USE_PACMAN:-0} == 1 || $USE_PORTS == 1 ]]; then
        sudo test -d "$mariadb_data" && [[ -n "$(sudo ls -A "$mariadb_data" 2>/dev/null)" ]] && has_mariadb_data=1
    else
        [[ -d "$mariadb_data" ]] && [[ -n "$(ls -A "$mariadb_data" 2>/dev/null)" ]] && has_mariadb_data=1
    fi

    if [[ $has_mariadb_data == 1 ]]; then
        # Handle existing backup
        if [[ -d "$DATA_BACKUP_DIR" ]]; then
            local timestamp
            timestamp=$(date "+%Y%m%d_%H%M%S")
            local archived_backup="${BASE_DIR}/data_backup_${timestamp}"
            if [[ $USE_APT == 1 || ${USE_PACMAN:-0} == 1 || $USE_PORTS == 1 ]]; then
                sudo mv "$DATA_BACKUP_DIR" "$archived_backup" 2>/dev/null || true
            else
                mv "$DATA_BACKUP_DIR" "$archived_backup" 2>/dev/null || true
            fi
            print_ok "Archived existing backup to ${archived_backup}"
        fi

        # Copy entire data directory for full restore on reinstall.
        # apt/pacman datadir is 700 mysql:mysql — must copy as root or the system
        # schema and user databases are silently skipped (cp exits 0).
        # ports datadir is owned by _mysql — same sudo requirement.
        if [[ $USE_APT == 1 || ${USE_PACMAN:-0} == 1 || $USE_PORTS == 1 ]]; then
            sudo cp -r "$mariadb_data" "$DATA_BACKUP_DIR" 2>/dev/null || true
        else
            cp -r "$mariadb_data" "$DATA_BACKUP_DIR" 2>/dev/null || true
        fi
        print_ok "Backed up MariaDB data to ${DATA_BACKUP_DIR}"
    else
        print_info "No MariaDB data to back up"
    fi

    # Uninstall packages
    if [[ $USE_APT == 1 ]]; then
        # Collect ALL installed php packages (versioned + metas + phpmyadmin deps),
        # so nothing lingers regardless of which PHP versions are present
        local php_all
        php_all=$(dpkg -l 2>/dev/null | awk '/^ii/{print $2}' | grep -E '^(php|libapache2-mod-php)' | tr '\n' ' ')
        sudo DEBIAN_FRONTEND=noninteractive apt remove -y apache2 mariadb-server $php_all 2>/dev/null || true
        sudo DEBIAN_FRONTEND=noninteractive apt autoremove -y 2>/dev/null || true

        # Remove phpMyAdmin tarball install (if present)
        sudo rm -rf /usr/share/phpmyadmin 2>/dev/null || true

        # Remove runtime state dirs — configs in /etc are preserved by apt remove
        # (conffiles), user data is in www/ + data_backup. /var/lib holds only
        # runtime state (sessions, tmp, sockets) safe to purge for a fresh start.
        sudo rm -rf /var/lib/apache2 /var/lib/php /var/lib/phpmyadmin 2>/dev/null || true
        # Remove the phpup-managed Apache FPM conf (regenerated on reinstall)
        sudo rm -f "$(apache_fpm_conf)" "$(apache_fpm_conf).phpup.bak" 2>/dev/null || true
        # /var/lib/mysql is the live datadir — its contents were backed up above;
        # removing it gives a genuinely fresh reinstall. Configs stay in /etc/mysql.
        sudo rm -rf /var/lib/mysql 2>/dev/null || true
        print_ok "Removed runtime state (/var/lib)"
        print_ok "Uninstalled packages"
    elif [[ ${USE_PACMAN:-0} == 1 ]]; then
        # Disable stack services before removal
        local _unit
        for _unit in httpd mariadb php-fpm php-fpm-legacy; do
            sudo systemctl disable "$_unit" 2>/dev/null || true
        done

        # Collect installed stack packages (only those actually installed)
        local stack_candidates=(
            apache mariadb mariadb-lts phpmyadmin
            php php-fpm php-gd php-sqlite php-sodium
            php-legacy php-legacy-fpm php-legacy-gd php-legacy-sqlite php-legacy-sodium
        )
        local to_remove=() _p
        for _p in "${stack_candidates[@]}"; do
            pacman -Q "$_p" &>/dev/null && to_remove+=("$_p")
        done
        if [[ ${#to_remove[@]} -gt 0 ]]; then
            sudo pacman -Rs --noconfirm "${to_remove[@]}" 2>/dev/null \
                || sudo pacman -R --noconfirm "${to_remove[@]}" 2>/dev/null || true
        fi

        # Remove phpMyAdmin tarball, runtime state, and phpup-managed drop-ins
        sudo rm -rf /usr/share/phpmyadmin /var/lib/phpmyadmin /var/lib/mysql 2>/dev/null || true
        sudo rm -f "$(apache_fpm_conf)" "$(apache_fpm_conf).phpup.bak" \
            /etc/httpd/conf/conf.d/phpup-phpmyadmin.conf \
            /etc/my.cnf.d/99-phpup.cnf 2>/dev/null || true
        sudo rm -f /etc/systemd/system/httpd.service.d/phpup.conf \
            /etc/systemd/system/mariadb.service.d/phpup.conf \
            /etc/systemd/system/php-fpm.service.d/phpup.conf \
            /etc/systemd/system/php-fpm-legacy.service.d/phpup.conf 2>/dev/null || true
        sudo systemctl daemon-reload 2>/dev/null || true

        # Remove /usr/local/bin/php ONLY if it is phpup's symlink to /usr/bin/php*
        pacman_set_cli_slot php

        print_ok "Removed runtime state and systemd drop-ins"
        print_ok "Uninstalled packages"
    elif [[ $USE_PORTS == 1 ]]; then
        # Uninstall leaf-first (dependents before dependencies) so port does not
        # prompt. Do NOT use `port -y` — it is a dry run, not confirm-skip.
        local stack_ports=("${PHP_PORT}-apache2handler" "${PHP_PORT}-mysql" "${PHP_PORT}-curl" \
            "${PHP_PORT}-gd" "${PHP_PORT}-intl" "${PHP_PORT}-mbstring" "${PHP_PORT}-sqlite" \
            "${PHP_PORT}-openssl" "${PHP_PORT}" "apache2" "${MARIADB_PORT}-server" "${MARIADB_PORT}")
        for p in "${stack_ports[@]}"; do
            sudo "${PORT_PREFIX}/bin/port" uninstall "$p" 2>/dev/null || true
        done
        # Safety net if any uninstall was blocked by dependents
        sudo "${PORT_PREFIX}/bin/port" uninstall --follow-dependents "${MARIADB_PORT}-server" apache2 2>/dev/null || true
        print_ok "Uninstalled packages"
    else
        brew uninstall httpd 2>/dev/null || true
        brew uninstall mariadb 2>/dev/null || true
        brew uninstall php 2>/dev/null || true
        brew uninstall phpmyadmin 2>/dev/null || true
        brew autoremove 2>/dev/null || true
        brew cleanup 2>/dev/null || true
        # Force-remove any lingering kegs (phpMyAdmin twig cache owned by _www can block rm -rf)
        for f in httpd mariadb php phpmyadmin; do
            brew uninstall --force --ignore-dependencies "$f" 2>/dev/null || true
        done
        print_ok "Uninstalled packages"
    fi

    # Clean up backend leftovers that survive uninstall
    if [[ $USE_PORTS == 1 ]]; then
        # MariaDB data dir (already backed up above) + runtime state; keep
        # /opt/local/etc configs (parity with apt keeping /etc — restored on reinstall)
        sudo rm -rf "${PORT_PREFIX}/var/db/${MARIADB_PORT}" 2>/dev/null || true
        sudo rm -rf "${PORT_PREFIX}/var/log/${MARIADB_PORT}" 2>/dev/null || true
        sudo rm -rf "${PORT_PREFIX}/var/run/${MARIADB_PORT}" 2>/dev/null || true
        sudo rm -rf "${PMA_DIR}" 2>/dev/null || true
        print_ok "Removed MariaDB data dir and phpMyAdmin tarball"
        # Build cache note: MacPorts keeps compiled port archives in
        # /opt/local/var/macports/software — uninstall leaves them in place,
        # so reinstall/version-switch reuse the cache instead of recompiling.
        print_info "MacPorts build cache kept (reinstall will be fast). Clear with: sudo port clean --all"
        [[ -d "${PORT_PREFIX}/var/db/${MARIADB_PORT}" ]] && print_warn "Run: sudo rm -rf ${PORT_PREFIX}/var/db/${MARIADB_PORT}"
        # Restore PATH: remove the phpup-added shell profile lines so new
        # login shells no longer point at /opt/local (Apple's /usr/bin php
        # returns as the default after the stack is gone).
        local marker="# phpup: keep MacPorts binaries ahead of system (/usr/bin)"
        if grep -qF "$marker" "$SHELL_PROFILE" 2>/dev/null; then
            local filtered_profile
            filtered_profile=$(grep -vF -e "$marker" -e 'export PATH="/opt/local/bin:/opt/local/sbin:$PATH"' "$SHELL_PROFILE" 2>/dev/null)
            printf '%s\n' "$filtered_profile" > "$SHELL_PROFILE" 2>/dev/null
            print_ok "Restored shell PATH in ${SHELL_PROFILE}"
        fi
    elif [[ $USE_APT == 0 && ${USE_PACMAN:-0} == 0 ]]; then
        # Remove MariaDB data dir (brew uninstall leaves it behind)
        local mariadb_data="${BREW_PREFIX}/var/mysql"
        rm -rf "$mariadb_data" 2>/dev/null || true
        print_ok "Removed MariaDB data directory"

        # Warn if any Cellar skeletons remain (broken package state)
        for cellar_dir in httpd mariadb php phpmyadmin; do
            if [[ -d "${BREW_PREFIX}/Cellar/${cellar_dir}" ]]; then
                print_warn "Cellar/${cellar_dir} still present — run: sudo rm -rf ${BREW_PREFIX}/Cellar/${cellar_dir}"
            fi
        done

        # Remove stale launchagent plists
        rm -f "${HOME}/Library/LaunchAgents/homebrew.mxcl.*.plist" 2>/dev/null || true
        print_ok "Removed stale LaunchAgent plists"
    fi

    # Remove the apt MariaDB-generated feedback.cnf (feedback=OFF) on ALL
    # backends: MySQL 26+ treats 'feedback' as an unknown variable and aborts,
    # and on Linux a brew/ports MySQL reads the same /etc/mysql include chain,
    # so the file would break a foreign MySQL after a phpup reinstall. It only
    # exists on Debian/Ubuntu (apt MariaDB postinst); a harmless no-op elsewhere.
    sudo rm -f /etc/mysql/mariadb.conf.d/feedback.cnf 2>/dev/null || true

    # Remove remaining logs
    rm -rf "$LOGS_DIR" 2>/dev/null || true
    print_ok "Removed logs"

    # Clear config
    clear_config
    print_ok "Cleared phpup config"

    # Reset detection
    APACHE=0; MARIADB=0; PHP=0; PHPMYADMIN=0; STACK=0

    printf "\n"
    print_ok "DELETION COMPLETE!"
    printf "${GREEN}Your website files are preserved in: %s${RESET}\n" "$DOC_ROOT"
    printf "${GREEN}Your databases are preserved in:   %s${RESET}\n" "$DATA_BACKUP_DIR"
    if [[ $USE_PORTS == 1 ]]; then
        printf "${GREEN}Your config files are preserved in: /opt/local/etc (restored on reinstall)${RESET}\n"
    else
        printf "${GREEN}Your config files are preserved in: /etc (restored on reinstall)${RESET}\n"
    fi
    printf "\n"
    read -r -p "Press Enter to continue..."
}

# ---- Forced Update / Version Switching ----------------------
# All apt PHP series available (e.g. 8.0 8.1 8.2 ...), ascending.
# $1 = optional floor ("8.2") — filters to that series and newer.
apt_php_series() {
    local series
    series=$(apt-cache pkgnames 'php8.' 2>/dev/null | grep -E '^php8\.[0-9]+$' | sed 's/^php//' | sort -V)
    if [[ -n "$1" ]]; then
        local fmaj="${1%%.*}" fmin="${1##*.}"
        echo "$series" | awk -F. -v fmaj="$fmaj" -v fmin="$fmin" '$1 > fmaj || ($1 == fmaj && $2 >= fmin)'
    else
        echo "$series"
    fi
}

php_is_prerelease() {
    # True for an alpha, beta, RC or preview build. One rule for every surface
    # that has to tell a pre-release from the stable release it looks like, so
    # the marker, the latest-stable search and any future caller cannot drift.
    case "$1" in
        *alpha*|*beta*|*RC*|*rc*|*preview*) return 0 ;;
        *) return 1 ;;
    esac
}

latest_php_version() {
    # Latest stable PHP version available via apt (e.g. 8.5), skipping pre-releases
    local version candidate latest=""
    for version in $(apt_php_series); do
        candidate=$(apt-cache policy "php${version}" 2>/dev/null | awk '/Candidate:/{print $2; exit}')
        [[ -n "$candidate" ]] || continue
        php_is_prerelease "$candidate" && continue
        latest="$version"
    done
    echo "$latest"
}

php_active_pkgs() {
    # Versioned package set for the ACTIVE PHP version (e.g. php8.5-*), else meta fallback
    local pver
    pver=$("$(apt_php_bin)" -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;' 2>/dev/null)
    if [[ -n "$pver" ]]; then
        echo "php${pver} php${pver}-cli php${pver}-fpm php${pver}-curl php${pver}-gd php${pver}-intl php${pver}-mbstring php${pver}-mysql php${pver}-sqlite3 php${pver}-xml php${pver}-zip php${pver}-bcmath php${pver}-bz2"
    else
        echo "php php-curl php-gd php-intl php-mbstring php-mysql php-sqlite3 php-fpm"
    fi
}

install_php_version_apt() {
    # Install versioned PHP packages and make them the CLI default. FPM/Apache
    # activation is the caller's job (configure_apache_apt for fresh install,
    # switch_fpm_apt for version switches) so ini edits happen before FPM starts.
    local target="$1"
    if ! sudo DEBIAN_FRONTEND=noninteractive apt install -y \
        "php${target}" "php${target}-cli" "php${target}-fpm" "php${target}-curl" "php${target}-gd" \
        "php${target}-intl" "php${target}-mbstring" "php${target}-mysql" \
        "php${target}-sqlite3" "php${target}-xml" "php${target}-zip" \
        "php${target}-bcmath" "php${target}-bz2"; then
        return 1
    fi

    # Switch CLI alternative to the new version
    sudo update-alternatives --set php "/usr/bin/php${target}" 2>/dev/null || true
    APT_PHP_BIN_CACHE=""

    return 0
}

# ---- apt Repo Helpers ----------------------------------------
os_codename() {
    # Distro codename for apt source lines (e.g. bookworm, noble)
    grep -E '^VERSION_CODENAME=' /etc/os-release 2>/dev/null | cut -d= -f2
}

# Idempotent apt repo bootstrap. $1 = existing-repo marker (grep pattern),
# $2 = key URL, $3 = key destination, $4 = source list file,
# $5 = source line, $6 = display label. Returns 0 when present/added.
add_apt_repo() {
    local marker="$1" key_url="$2" key_dest="$3" list_file="$4" source_line="$5" label="$6"
    if grep -rq "$marker" /etc/apt/sources.list.d/ 2>/dev/null; then
        return 0
    fi
    print_info "Adding ${label} repository..."
    sudo curl -fsSL "$key_url" -o "$key_dest" 2>/dev/null || {
        print_err "Failed to fetch ${label} repository key."
        return 1
    }
    echo "$source_line" | sudo tee "$list_file" > /dev/null
    apt_update_quiet
    print_ok "Added ${label} repository"
    return 0
}

ensure_php_repo() {
    # ondrej/php repo (deb.sury.org) provides PHP 8.2+ on Debian & Ubuntu
    local codename
    codename=$(os_codename)
    if [[ -z "$codename" ]]; then
        print_err "Cannot determine OS codename — cannot add PHP repository."
        return 1
    fi

    add_apt_repo "packages.sury.org" \
        "https://packages.sury.org/php/apt.gpg" \
        "/etc/apt/trusted.gpg.d/php.gpg" \
        "/etc/apt/sources.list.d/phpup-php.list" \
        "deb https://packages.sury.org/php/ ${codename} main" \
        "ondrej/php"
    return $?
}

# ---- phpMyAdmin Tarball Helpers ------------------------------
latest_pma_version() {
    # Latest stable phpMyAdmin version from phpmyadmin.net
    curl -s https://www.phpmyadmin.net/home_page/version.txt 2>/dev/null | head -1 | tr -d '[:space:]'
}

install_pma_tarball() (
    local version="$1" pma_dir="$2"
    local archive_name="phpMyAdmin-${version}-all-languages"
    local url="https://files.phpmyadmin.net/phpMyAdmin/${version}/${archive_name}.tar.gz"
    local tmp_dir stage="" keep_stage=0
    tmp_dir=$(mktemp -d) || return 1
    trap 'rm -rf "$tmp_dir"; if [[ -n "$stage" && $keep_stage == 0 ]]; then sudo rm -rf "$stage"; fi' EXIT

    print_info "Downloading phpMyAdmin ${version}..."
    curl -fsSL --connect-timeout 30 "$url" -o "$tmp_dir/phpmyadmin.tar.gz" || return 1

    print_info "Extracting phpMyAdmin..."
    if ! tar -xzf "$tmp_dir/phpmyadmin.tar.gz" -C "$tmp_dir" ||
        [[ ! -f "$tmp_dir/$archive_name/index.php" ]]; then
        print_err "phpMyAdmin archive is invalid or missing index.php."
        return 1
    fi
    printf '%s\n' "$version" > "$tmp_dir/$archive_name/phpup-version.txt" || return 1

    # Stage beside the destination so the final rename stays on one filesystem.
    # Preserve the old installation until a validated replacement is ready.
    sudo mkdir -p "$(dirname "$pma_dir")" || return 1
    if ! sudo mkdir "${pma_dir}.phpup-stage"; then
        print_err "Could not stage phpMyAdmin at ${pma_dir}.phpup-stage."
        return 1
    fi
    stage="${pma_dir}.phpup-stage"
    sudo cp -R "$tmp_dir/$archive_name" "$stage/new" || return 1
    if [[ -e "$pma_dir" || -L "$pma_dir" ]]; then
        sudo mv "$pma_dir" "$stage/previous" || return 1
        keep_stage=1
    fi
    if ! sudo mv "$stage/new" "$pma_dir"; then
        if [[ $keep_stage == 1 ]]; then
            if sudo mv "$stage/previous" "$pma_dir"; then
                keep_stage=0
            else
                print_err "Could not restore phpMyAdmin. Previous installation is at $stage/previous."
            fi
        fi
        return 1
    fi
    keep_stage=0
)

# ---- MariaDB Repo Helpers ------------------------------------
latest_mariadb_series() {
    # Latest stable MariaDB major.minor series (e.g. "12.3")
    # The REST API returns minified JSON. Split on each release object,
    # find the first Stable one, and extract its release_id.
    curl -s "https://downloads.mariadb.org/rest-api/mariadb/" 2>/dev/null | \
        awk -v RS='{"release_id"' '/release_status.*Stable/{print $2; exit}' FS='"'
}

ensure_mariadb_repo() {
    local series
    series=$(latest_mariadb_series)
    if [[ -z "$series" ]]; then
        print_err "Cannot determine latest MariaDB version — skipping repo setup."
        return 1
    fi

    local distro_path codename
    . /etc/os-release
    if [[ "$ID" == "ubuntu" ]]; then
        distro_path="ubuntu"
    else
        distro_path="debian"
    fi
    codename=$(os_codename)
    if [[ -z "$codename" ]]; then
        print_err "Cannot determine OS codename — cannot add MariaDB repository."
        return 1
    fi

    add_apt_repo "mariadb.org" \
        "https://mariadb.org/mariadb_release_signing_key.asc" \
        "/etc/apt/trusted.gpg.d/mariadb.asc" \
        "/etc/apt/sources.list.d/phpup-mariadb.list" \
        "deb [signed-by=/etc/apt/trusted.gpg.d/mariadb.asc] https://deb.mariadb.org/${series}/${distro_path} ${codename} main" \
        "MariaDB.org"
    return $?
}

switch_php_apt() {
    if ! ensure_php_repo; then
        printf "\n"
        read -r -p "Press Enter to return to the dashboard..."
        return
    fi

    # Sync php meta packages to the repo's versions so U doesn't list them
    # (metas are pointers only — active versioned FPM is untouched)
    print_info "Syncing PHP meta packages..."
    if ! sudo apt-get install --only-upgrade -y \
        php php-curl php-gd php-intl php-mbstring php-mysql php-sqlite3 \
        php-xml php-zip php-bcmath php-bz2 php-fpm &>/dev/null; then
        print_warn "PHP meta packages could not be synced — continuing with what is installed."
    else
        print_ok "PHP meta packages up to date"
    fi

    # Current active version
    local current
    current=$("$(apt_php_bin)" -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;' 2>/dev/null)

    # Available versions (8.2 to latest)
    local versions
    versions=$(apt_php_series "$PHP_MIN_SERIES")

    if [[ -z "$versions" ]]; then
        print_err "No PHP ${PHP_MIN_SERIES}+ versions found via apt."
        printf "\n"
        read -r -p "Press Enter to return to the dashboard..."
        return
    fi

    printf "\n${CYAN}Available PHP versions:${RESET}\n"

    local i=1 v candidate_ver
    declare -a opts=()
    while read -r v; do
        local tag="" pre=""
        # Flag pre-release series (alpha/beta/RC) so switching to one is an
        # informed choice — same honest-disclosure rule as Windows fu.
        candidate_ver=$(apt-cache policy "php${v}" 2>/dev/null | awk '/Candidate:/{print $2; exit}' | tr '[:upper:]' '[:lower:]')
        if [[ "$candidate_ver" == *alpha* || "$candidate_ver" == *beta* || "$candidate_ver" == *rc* || "$candidate_ver" == *preview* ]]; then
            pre=" ${YELLOW}(pre-release)${RESET}"
        fi
        if [[ "$v" == "$current" ]]; then
            tag=" ${GREEN}(active)${RESET}"
        elif [[ -x "/usr/bin/php${v}" ]]; then
            tag=" ${YELLOW}(installed)${RESET}"
        fi
        printf "  %d) PHP %s%b%b\n" "$i" "$v" "$tag" "$pre"
        opts[$i]="$v"
        ((i++))
    done <<< "$versions"

    printf "\n${BOLD}Enter the number of the PHP version to switch to (or press Enter to cancel):${RESET} "
    read -r choice

    if [[ -z "$choice" ]]; then
        print_info "No change made."
        printf "\n"
        read -r -p "Press Enter to return to the dashboard..."
        return
    fi

    local target="${opts[$choice]}"
    if [[ -z "$target" ]]; then
        print_err "Invalid selection."
        printf "\n"
        read -r -p "Press Enter to return to the dashboard..."
        return
    fi

    # Short-circuit only when FPM is already serving this version. On a
    # legacy mod_php box (no FPM active) selecting the same version must still
    # run the migration: install FPM packages, wire Apache to the socket,
    # disable mod_php.
    if [[ "$target" == "$current" ]] && [[ "$(fpm_active_version || true)" == "$target" ]]; then
        print_ok "PHP ${target} is already active."
        printf "\n"
        read -r -p "Press Enter to return to the dashboard..."
        return
    fi

    print_info "Installing PHP ${target} packages..."

    if ! install_php_version_apt "$target"; then
        print_err "Failed to install PHP ${target}."
        printf "\n"
        read -r -p "Press Enter to return to the dashboard..."
        return
    fi

    # Re-apply PHP config for the new version (fpm + cli ini)
    configure_php_apt

    # Activate FPM + Apache for the new version (idempotent; rolls back on failure)
    if ! switch_fpm_apt "$target"; then
        print_err "PHP-FPM switch to ${target} failed."
        printf "\n"
        read -r -p "Press Enter to return to the dashboard..."
        return
    fi

    detect_all
    save_config "$BASE_DIR" "$APACHE_VERSION" "$MARIADB_VERSION" "$PHP_VERSION" "$PHPMYADMIN_VERSION"

    print_ok "PHP switched to ${target} (previous version kept installed — switch back anytime with fu)"
    printf "\n${BOLD}Verification:${RESET}\n"
    printf "  PHP CLI:    %s\n" "$("$(apt_php_bin)" -r 'echo PHP_VERSION;' 2>/dev/null)"
    printf "  PHP-FPM:    %s (%s)\n" "$target" "$(systemctl is-active "php${target}-fpm" 2>/dev/null)"
    printf "  Apache PHP: %s\n" "$(verify_apache_php || echo "unreachable")"
    printf "  TLS from PHP: %s\n" "$(verify_php_tls || echo "failed (CA bundle / openssl)")"
    printf "\n"
    read -r -p "Press Enter to return to the dashboard..."
}

# Shared fu menu: render the numbered PHP list, read + validate the choice.
# $1 = backend ("ports" | "brew"), $2 = current php name, $3 = empty-list
# warning text, $4+ = candidate names. Echoes the chosen target ("" = skip).
# Dotted input maps per backend: ports "8.4" -> php84, brew -> php@8.4.
#
# STREAMS: both callers capture this function with $( ), so everything the user
# must SEE goes to stderr and stdout carries nothing but the returned target.
# Anything printed to stdout here is swallowed into $target instead of reaching
# the terminal: the menu vanishes and the Enter-to-skip case returns a non-empty
# string, so the caller switches PHP when the user asked it not to.
php_switch_prompt() {
    local backend="$1" current_php="$2" empty_warn="$3"; shift 3
    local -a php_names=("$@")
    local i=0 choice target=""
    printf "\n${CYAN}Available PHP versions:${RESET}\n" >&2
    for name in "${php_names[@]}"; do
        i=$((i+1))
        if [[ "$name" == "$current_php" ]]; then
            printf "  ${GREEN}%d) %s${RESET} (current)\n" "$i" "$name" >&2
        else
            printf "  %d) %s\n" "$i" "$name" >&2
        fi
    done
    if [[ $i -eq 0 ]]; then
        print_warn "$empty_warn" >&2
        printf "\n" >&2
        read -r -p "Press Enter to return to the dashboard..."
        return 1
    fi
    printf "\n${BOLD}Enter the number of the version to switch to (e.g. 3), a version like 8.4, or press Enter to skip:${RESET} " >&2
    read -r choice
    if [[ -n "$choice" ]]; then
        # N5: validate FIRST — only a menu number or a plain version/formula
        # string may reach the sudo'd commands below (no free-form injection).
        if [[ "$choice" =~ ^[0-9]+$ ]]; then
            if [[ "$choice" -ge 1 && "$choice" -le "$i" ]]; then
                # The menu numbers from 1, but $@ re-indexes the array from 0.
                target="${php_names[$((choice - 1))]}"
            else
                print_err "Invalid choice '${choice}' — pick a number from the list (nothing was changed)" >&2
                printf "\n" >&2
                read -r -p "Press Enter to return to the dashboard..."
                return 1
            fi
        elif [[ "$choice" =~ ^[0-9]+\.[0-9]+$ ]]; then
            # dotted version (8.4) → backend name: ports php84 (no dot), brew php@8.4
            if [[ "$backend" == "ports" ]]; then
                target="php$(printf '%s' "$choice" | tr -d '.')"
            else
                target="php@${choice}"
            fi
            if ! printf '%s\n' "${php_names[@]}" | grep -qx "$target"; then
                print_err "PHP ${choice} is not available (nothing was changed)" >&2
                printf "\n" >&2
                read -r -p "Press Enter to return to the dashboard..."
                return 1
            fi
        elif [[ "$choice" =~ ^(php8[0-9]+|php@[0-9]+\.[0-9]+)$ ]]; then
            target="$choice"
            if ! printf '%s\n' "${php_names[@]}" | grep -qx "$target"; then
                print_err "PHP ${choice} is not available (nothing was changed)" >&2
                printf "\n" >&2
                read -r -p "Press Enter to return to the dashboard..."
                return 1
            fi
        else
            print_err "Invalid input '${choice}' — expected a number or a version like 8.4 (nothing was changed)" >&2
            printf "\n" >&2
            read -r -p "Press Enter to return to the dashboard..."
            return 1
        fi
    fi
    echo "$target"
}

pacman_php_pkgs() {
    # Package set for an Arch/Omarchy PHP slot ("php" or "php-legacy")
    local slot="${1:-php}"
    if [[ "$slot" == "php-legacy" ]]; then
        echo "php-legacy php-legacy-fpm php-legacy-gd php-legacy-sqlite php-legacy-sodium"
    else
        echo "php php-fpm php-gd php-sqlite php-sodium"
    fi
}

pacman_php_ready() {
    local -a packages
    read -r -a packages <<< "$(pacman_php_pkgs "$1")"
    pacman -Q "${packages[@]}" &>/dev/null
}

install_php_slot_pacman() {
    local slot="$1"
    # shellcheck disable=SC2046
    if ! sudo pacman -S --needed --noconfirm $(pacman_php_pkgs "$slot"); then
        return 1
    fi
    pacman_set_cli_slot "$slot"
    return 0
}

switch_php_pacman() {
    local current_slot
    current_slot=$(pacman_php_slot || echo "php")

    local -a slots=()
    local -a labels=()
    local slot ver series tag pre bin_path
    for slot in php-legacy php; do
        ver=$(pacman -Si "$slot" 2>/dev/null | awk '/^Version/{print $3; exit}' | sed 's/^[0-9]*://; s/-.*//')
        [[ -z "$ver" ]] && ver=$(pacman_pkg_version "$slot")
        [[ -z "$ver" ]] && continue
        series="${ver%.*}"
        slots+=("$slot")
        pre=""
        if php_is_prerelease "$ver"; then
            pre=" ${YELLOW}(pre-release)${RESET}"
        fi
        bin_path="/usr/bin/${slot}"
        tag=""
        if [[ "$slot" == "$current_slot" ]]; then
            tag=" ${GREEN}(active)${RESET}"
        elif [[ -x "$bin_path" ]] && pacman -Q "$slot" &>/dev/null; then
            tag=" ${YELLOW}(installed)${RESET}"
        fi
        labels+=("PHP ${series} (${ver}, ${slot})${tag}${pre}")
    done

    if [[ ${#slots[@]} -eq 0 ]]; then
        print_err "No PHP packages found in pacman repositories."
        printf "\n"
        read -r -p "Press Enter to return to the dashboard..."
        return
    fi

    printf "\n${CYAN}Available PHP versions (Arch official repos):${RESET}\n"
    local i
    for ((i = 0; i < ${#slots[@]}; i++)); do
        printf "  %d) %b\n" "$((i + 1))" "${labels[$i]}"
    done

    printf "\n${BOLD}Enter the number of the PHP version to switch to (or press Enter to cancel):${RESET} "
    read -r choice

    if [[ -z "$choice" ]]; then
        print_info "No change made."
        printf "\n"
        read -r -p "Press Enter to return to the dashboard..."
        return
    fi

    if [[ ! "$choice" =~ ^[0-9]+$ ]] || [[ "$choice" -lt 1 || "$choice" -gt ${#slots[@]} ]]; then
        print_err "Invalid selection."
        printf "\n"
        read -r -p "Press Enter to return to the dashboard..."
        return
    fi

    local target="${slots[$((choice - 1))]}"
    if [[ "$target" == "$current_slot" ]] && [[ "$(fpm_active_version || true)" == "$target" ]]; then
        print_ok "${target} is already active."
        printf "\n"
        read -r -p "Press Enter to return to the dashboard..."
        return
    fi

    print_info "Installing ${target} packages..."
    if ! install_php_slot_pacman "$target"; then
        print_err "Failed to install ${target}."
        printf "\n"
        read -r -p "Press Enter to return to the dashboard..."
        return
    fi

    configure_php_pacman "$target"

    if ! switch_fpm_pacman "$target"; then
        print_err "PHP-FPM switch to ${target} failed."
        printf "\n"
        read -r -p "Press Enter to return to the dashboard..."
        return
    fi

    detect_all
    save_config "$BASE_DIR" "$APACHE_VERSION" "$MARIADB_VERSION" "$PHP_VERSION" "$PHPMYADMIN_VERSION"

    local fpm_unit
    fpm_unit=$(fpm_unit_name "$target")
    print_ok "PHP switched to ${target} (previous slot kept installed — switch back anytime with fu)"
    printf "\n${BOLD}Verification:${RESET}\n"
    printf "  PHP CLI:      %s (%s)\n" "$("$(pacman_php_bin)" -r 'echo PHP_VERSION;' 2>/dev/null)" "$(pacman_php_bin)"
    printf "  PHP-FPM:      %s (%s)\n" "$fpm_unit" "$(systemctl is-active "$fpm_unit" 2>/dev/null)"
    printf "  Apache PHP:   %s\n" "$(verify_apache_php || echo "unreachable")"
    printf "  TLS from PHP: %s\n" "$(verify_php_tls || echo "failed (CA bundle / openssl)")"
    printf "\n"
    read -r -p "Press Enter to return to the dashboard..."
}

cmd_forced_update() {
    if [[ $STACK == 0 ]]; then
        print_err "Nothing to switch — stack is not installed."
        printf "\n"
        read -r -p "Press Enter to continue..."
        return
    fi

    printf "\n${BOLD}PHP Version Switch${RESET}\n\n"

    if [[ $USE_APT == 1 ]]; then
        ensure_php_repo 2>/dev/null || true
        switch_php_apt
        return
    fi

    if [[ ${USE_PACMAN:-0} == 1 ]]; then
        switch_php_pacman
        return
    fi

    if [[ $USE_PORTS == 1 ]]; then
        # List AVAILABLE php8X ports from the tree (8.2 → latest stable). The port
        # name regex excludes devel/pre-release ports; MacPorts stable ports don't
        # use alpha/beta/rc version suffixes so no version-level filter is needed.
        local -a php_names
        local php_list current_php i choice target
        # capture "name version" pairs, e.g. "php85 8.5.9"
        php_list=$("${PORT_PREFIX}/bin/port" list 'php8[0-9]' 2>/dev/null | \
            awk '$1 ~ /^php8[0-9]+$/ {v=$2; sub(/^@/, "", v); print $1, v}' | \
            awk -F'php8' '$2 >= 2 {print $0}' | \
            sort -V)
        current_php=$(sudo "${PORT_PREFIX}/bin/port" select --list php 2>/dev/null | awk '/\(active\)/ {print $1}')
        php_names=()
        i=0
        while read -r name ver; do
            i=$((i+1))
            php_names[$i]="$name"
        done <<< "$php_list"

        target=$(php_switch_prompt "ports" "$current_php" "No PHP versions found in the MacPorts tree — run Update (U) to refresh the ports tree first" "${php_names[@]}")
        [[ $? -ne 0 ]] && return
        if [[ -n "$target" ]]; then
            # If the user picked the version already active, no work needed —
            # say so instead of reinstalling it.
            if [[ "$target" == "$current_php" ]]; then
                print_ok "${target} is already the active PHP version — nothing to do"
                printf "\n"
                read -r -p "Press Enter to return to the dashboard..."
                return
            fi
            print_info "Installing ${target} + Apache handler..."
            print_info "First switch may take a while — PHP compiles from source on macOS 10.x (later switches reuse the cache)."
            # F1: stream live so the user sees progress — $? captures port's real
            # exit status so a failed install can NEVER rewrite httpd.conf to a
            # dead LoadModule line.
            sudo "${PORT_PREFIX}/bin/port" -N install "$target" "${target}-apache2handler" "${target}-mysql" \
                "${target}-curl" "${target}-gd" "${target}-intl" "${target}-mbstring" \
                "${target}-sqlite" "${target}-openssl" 2>&1
            local install_status=$?
            if [[ $install_status -ne 0 ]]; then
                print_err "Failed to install ${target} (port install exited ${install_status}) — httpd.conf left untouched"
                printf "\n"
                read -r -p "Press Enter to return to the dashboard..."
                return
            fi
            sudo "${PORT_PREFIX}/bin/port" select --set php "$target" 2>/dev/null || true
            PHP_PORT="$target"
            detect_all
            configure_apache_ports
            configure_php_ports
            sudo "${PORT_PREFIX}/bin/port" reload apache2 >/dev/null 2>&1 || sudo "${PORT_PREFIX}/sbin/apachectl" restart >/dev/null 2>&1
            detect_all
            save_config "$BASE_DIR" "$APACHE_VERSION" "$MARIADB_VERSION" "$PHP_VERSION" "$PHPMYADMIN_VERSION"
            print_ok "PHP switched to ${PHP_VERSION}"
        fi
        printf "\n"
        read -r -p "Press Enter to return to the dashboard..."
        return
    fi

    # Homebrew path — PHP version switching (numbered menu, same UX as ports)
    local -a php_names
    local php_list current_php i choice target formula
    local newest_alias active_canon
    # Brew keeps its NEWEST line as the un-suffixed meta formula ('php', also
    # accepted as php@X.Y); php@X.Y are the pinned OLDER lines. A list built from
    # php@X.Y alone therefore omits the newest PHP available.
    active_canon=$(brew_active_php)
    newest_alias=$(brew_newest_php_alias 2>/dev/null || true)
    php_list=$(brew_php_lines)
    # Show the newest line in its versioned alias form (php@8.5), so the menu
    # reads as versions and a typed version selects it.
    if [[ -n "$newest_alias" ]]; then
        php_list=$(printf '%s\n' "$php_list" | sed "s|^php$|${newest_alias}|")
    fi
    # Mark the entry that is currently linked — same form as the list above
    current_php="$active_canon"
    [[ "$current_php" == "php" && -n "$newest_alias" ]] && current_php="$newest_alias"
    php_names=()
    i=0
    while read -r formula; do
        i=$((i+1))
        php_names[$i]="$formula"
    done <<< "$php_list"

    target=$(php_switch_prompt "brew" "$current_php" "No versioned PHP formulae found in Homebrew — run Update (U) to refresh first" "${php_names[@]}")
    [[ $? -ne 0 ]] && return
    # The newest line is served by the meta 'php' formula — act on the canonical
    # name (what brew install/link expect) once the selection is made.
    [[ -n "$newest_alias" && "$target" == "$newest_alias" ]] && target="php"
    if [[ -n "$target" ]]; then
        # If the user picked the version already active, no work needed
        if [[ "$target" == "$active_canon" ]]; then
            print_ok "${target} is already the active PHP version — nothing to do"
            printf "\n"
            read -r -p "Press Enter to return to the dashboard..."
            return
        fi
        printf "\n"
        print_info "Switching PHP to ${target}..."
        if [[ $INTEL_BREW_NO_BOTTLES == 1 ]] && ! brew list --versions "$target" >/dev/null 2>&1; then
            print_note "This builds PHP from source on this Mac (Intel — Homebrew ships no bottles): expect 15-30 min."
        fi

        # Stop services (the ACTIVE php service — may be php@X.Y, not meta)
        sudo "${BREW_PREFIX}/bin/apachectl" stop 2>/dev/null
        brew_services stop "$(brew_active_php)" 2>/dev/null

        # Unlink any currently-linked PHP formula (meta or versioned), then
        # install + link the target — stream live so the user sees progress;
        # $? captures brew's real exit status so a failed install can never
        # be reported as a successful switch.
        # Defence in depth: $target must be a plain PHP formula name before the
        # unlink loop runs. Unlinking every PHP keg is destructive and happens
        # BEFORE the install, so it may never run on an unvalidated value — a
        # menu-return bug once unlinked the whole stack on the way to a failed
        # install, leaving no 'php' on PATH.
        if [[ ! "$target" =~ ^php(@[0-9]+\.[0-9]+)?$ ]]; then
            print_err "Refusing to switch — '${target}' is not a PHP formula name"
            printf "\n"
            read -r -p "Press Enter to return to the dashboard..."
            return
        fi

        # Unlink every PHP formula (canonical names) so exactly one owns the
        # prefix symlinks before the target is linked.
        for f in $(brew_php_lines); do
            brew unlink "$f" 2>/dev/null || true
        done
        HOMEBREW_NO_AUTO_UPDATE=1 brew install "$target" 2>&1
        local install_status=$?
        if [[ $install_status -ne 0 ]]; then
            print_err "Failed to install ${target} (brew install exited ${install_status}) — nothing was switched"
            printf "\n"
            read -r -p "Press Enter to return to the dashboard..."
            return
        fi
        HOMEBREW_NO_AUTO_UPDATE=1 brew link --overwrite --force "$target" 2>&1

        # Re-apply Apache config (PHP module path may have changed)
        BREW_PREFIX=$(brew --prefix)
        detect_all
        configure_apache
        configure_php

        # Start services (the NEW php service = the target formula)
        brew_services start "$target"
        sudo "${BREW_PREFIX}/bin/apachectl" restart 2>/dev/null

        detect_all
        save_config "$BASE_DIR" "$APACHE_VERSION" "$MARIADB_VERSION" "$PHP_VERSION" "$PHPMYADMIN_VERSION"

        print_ok "PHP switched to ${PHP_VERSION}"
    fi

    printf "\n"
    read -r -p "Press Enter to return to the dashboard..."
}

# ---- Restore on Reinstall -----------------------------------
check_restore_data() {
    if [[ -d "$DATA_BACKUP_DIR" ]] && [[ "$(ls -A "$DATA_BACKUP_DIR" 2>/dev/null)" ]]; then
        printf "\n"
        printf "${CYAN}Found database backup from a previous install: %s${RESET}\n" "$DATA_BACKUP_DIR"
        printf "${BOLD}Restore previous databases? [Y/n]:${RESET} "
        read -r restore

        if [[ "$restore" != "n" && "$restore" != "N" && "$restore" != "no" && "$restore" != "No" ]]; then
            # Stop MariaDB, replace data dir, start
            if [[ $USE_APT == 1 || ${USE_PACMAN:-0} == 1 ]]; then
                sudo systemctl stop mariadb 2>/dev/null
                sleep 1
                local mariadb_data="/var/lib/mysql"
                sudo rm -rf "$mariadb_data" 2>/dev/null || true
                sudo cp -r "$DATA_BACKUP_DIR" "$mariadb_data"
                sudo rm -rf "$DATA_BACKUP_DIR" 2>/dev/null || true
                sudo chown -R mysql:mysql "$mariadb_data" 2>/dev/null || true
                sudo systemctl start mariadb 2>/dev/null
            elif [[ $USE_PORTS == 1 ]]; then
                sudo "${PORT_PREFIX}/bin/port" unload "${MARIADB_PORT}-server" 2>/dev/null
                sleep 1
                local mariadb_data="${PORT_PREFIX}/var/db/${MARIADB_PORT}"
                sudo rm -rf "$mariadb_data" 2>/dev/null || true
                sudo cp -r "$DATA_BACKUP_DIR" "$mariadb_data"
                sudo rm -rf "$DATA_BACKUP_DIR" 2>/dev/null || true
                sudo chown -R _mysql:_mysql "$mariadb_data" 2>/dev/null || true
                sudo "${PORT_PREFIX}/bin/port" load "${MARIADB_PORT}-server" 2>/dev/null
            else
                brew_services stop mariadb 2>/dev/null
                sleep 1
                local mariadb_data="${BREW_PREFIX}/var/mysql"
                rm -rf "$mariadb_data" 2>/dev/null || true
                cp -r "$DATA_BACKUP_DIR" "$mariadb_data"
                rm -rf "$DATA_BACKUP_DIR" 2>/dev/null || true
                brew_services start mariadb
            fi
            sleep 2
            print_ok "Databases restored from backup"
        else
            print_info "Skipped database restore. Backup remains at: ${DATA_BACKUP_DIR}"
        fi
    fi
}


# One-time notice for an Intel Mac keeping the Homebrew backend: why brew is slow
# here, and how to move to the route that is still bottled. Shown once (marker
# file), because repeating it on every run is exactly what makes a dashboard noisy.
intel_brew_notice() {
    [[ $INTEL_BREW_NO_BOTTLES == 1 ]] || return 0
    local marker="${BASE_DIR}/.intel-brew-notice"
    [[ -f "$marker" ]] && return 0
    printf "\n"
    print_note "Homebrew has retired Intel Macs and ships no PHP bottles here, so PHP compiles from source (15-30 min per build)."
    print_info "MacPorts still bottles Intel and is the supported route:  PHPPUP_BACKEND=port"
    printf "\n"
    mkdir -p "$BASE_DIR" 2>/dev/null
    : > "$marker" 2>/dev/null || true
}

# ---- Backend Selection --------------------------------------
detect_backend() {
    # An explicit PHPPUP_BACKEND choice outranks everything else — including
    # platform defaults (Linux apt/pacman and Apple Silicon brew).
    local choice="${PHPPUP_BACKEND:-}"
    case "$choice" in
        pacman|arch)
            USE_PACMAN=1; USE_APT=0; USE_PORTS=0; HTTPD_USER="http"; return ;;
        apt|debian|ubuntu)
            USE_APT=1; USE_PACMAN=0; USE_PORTS=0; HTTPD_USER="www-data"; return ;;
        port|macports)
            USE_PORTS=1; USE_APT=0; USE_PACMAN=0; return ;;
        brew|homebrew)
            # Forcing brew on an Intel Mac is allowed, but it still means PHP
            # compiles from source — say so rather than pretending otherwise.
            USE_PORTS=0; USE_APT=0; USE_PACMAN=0
            [[ "$ARCH" == "x86_64" ]] && INTEL_BREW_NO_BOTTLES=1
            return
            ;;
    esac

    [[ $USE_APT == 1 || ${USE_PACMAN:-0} == 1 ]] && return   # Linux native backend, never touch

    # The backend you last used sticks. save_config() records package_manager on
    # every install and update; without this, the "existing Homebrew stack" rule
    # below silently pulled a ports stack back to brew on the next plain run, so
    # a ports user had to type PHPPUP_BACKEND=port every time. Only honoured when
    # that backend is still viable, so uninstalling one stack does not leave
    # phpup pointing at something that is gone.
    local saved
    saved=$(config_value package_manager 2>/dev/null || true)
    case "$saved" in
        port|macports)
            [[ -x "${PORT_PREFIX}/bin/port" ]] || PORT_PREFIX=$(config_value port_prefix 2>/dev/null || true)
            [[ -z "$PORT_PREFIX" ]] && PORT_PREFIX="/opt/local"
            if [[ -x "${PORT_PREFIX}/bin/port" ]]; then
                USE_PORTS=1
                return
            fi
            ;;
        brew|homebrew)
            # BREW_PREFIX is only populated when `brew` is on PATH. Over ssh, or
            # from a GUI launch, it may not be — and falling through to the
            # "existing Cellar" rule then reads as "no brew stack" and quietly
            # switches a brew user to ports. config.json records the prefix, so
            # use it as the second opinion.
            local bp="${BREW_PREFIX:-}"
            [[ -z "$bp" ]] && bp=$(config_value brew_prefix 2>/dev/null || true)
            if [[ -n "$bp" && -x "${bp}/bin/brew" ]]; then
                BREW_PREFIX="$bp"
                USE_PORTS=0
                [[ "$ARCH" == "x86_64" ]] && INTEL_BREW_NO_BOTTLES=1
                return
            fi
            ;;
    esac

    if [[ "$ARCH" == "arm64" ]]; then      # Q1: Apple Silicon = brew only
        USE_PORTS=0
        return
    fi
    # Intel (x86_64) below
    # No explicit choice → decide by availability/support.
    # Homebrew retired Intel x86_64 in September 2026 (Tier 3: no new bottles,
    # source-compile only; unsupported from 2027) and now points Intel users at
    # MacPorts. There are no PHP bottles for Intel any more, so every PHP
    # install or upgrade on brew compiles from source — 15-30 minutes each.
    # MacPorts still bottles Intel, so it is the supported route on every Intel
    # Mac, whatever the macOS version. (Apple Silicon returned above.)
    local want_ports=1

    # N3: backward compat — a working Homebrew stack already installed wins over
    # the MacPorts route when the natural routing would have picked ports
    # (Intel, since the natural routing now always picks ports). MacPorts stays
    # available via PHPPUP_BACKEND=port.
    if [[ $want_ports == 1 ]] && [[ -n "$BREW_PREFIX" ]] && { [[ -d "${BREW_PREFIX}/Cellar/httpd" ]] || [[ -d "${BREW_PREFIX}/Cellar/mariadb" ]] || [[ -d "${BREW_PREFIX}/Cellar/php" ]]; }; then
        USE_PORTS=0
        # Deliberately silent: detect_backend runs on every dashboard render, and
        # a banner above the dashboard each time is noise. The fact lives in the
        # dashboard header, with a one-time notice on first sighting and a cost
        # warning at the point of decision (install / update / fu).
        INTEL_BREW_NO_BOTTLES=1
        return
    fi

    USE_PORTS=$want_ports
}

# ============================================================
#  STACK HANDOVER — hand ports 80/3306 to a foreign stack and back
# ============================================================
# Design and rationale: .junk/2026-11-17-stack-switch-handover.md
#
# Hard rules, shared with the Windows implementation:
#   1. Never point either server at the other's data directory. phpup's MariaDB
#      and XAMPP's cannot share a datadir across a major version jump; a newer
#      server opening an older datadir is a one-way upgrade.
#   2. Never write inside the foreign stack. Its own launchers and binaries
#      are run; nothing else is touched.
#   3. Never kill by port. A listener is stopped only when its executable path
#      is provably under the named root; an unreadable path is reported.
#   4. No auto-detection. The caller names the stack or its alias.
#
# The registry lives in its own file rather than config.json: save_config()
# regenerates config.json wholesale on every install and update, so a key added
# there would be dropped by an unrelated run. One line per stack:
#   alias <TAB> path <TAB> kind <TAB> saved_apache <TAB> saved_mariadb
# An empty saved_* means no handover is outstanding for that stack.

FOREIGN_REGISTRY="${BASE_DIR}/foreign_stacks.tsv"
# Which root holds 80/3306 because phpup handed them over. A record, not
# an inference: written by the handover, removed by the way back, the same
# contract phpup.ps1 keeps in config.json so both scripts answer `active`.
FOREIGN_ACTIVE="${BASE_DIR}/foreign_active"
FOREIGN_ROOT=""
FOREIGN_KIND=""
FOREIGN_APACHE=""
FOREIGN_MYSQL=""
FOREIGN_PHP=""
FOREIGN_HTDOCS=""

detect_foreign_stack() {
    # Sets the FOREIGN_* globals. Returns 1 when the path is not a stack we can
    # drive, which is also how XAMPP-VM is rejected: it keeps everything inside a
    # VM image, has no xamppfiles directory, and never binds the host's 3306.
    local root="$1"
    FOREIGN_ROOT=""; FOREIGN_KIND=""; FOREIGN_APACHE=""; FOREIGN_MYSQL=""; FOREIGN_PHP=""; FOREIGN_HTDOCS=""
    [[ -n "$root" && -d "$root" ]] || return 1
    root="${root%/}"

    if [[ -x "${root}/xamppfiles/xampp" && -x "${root}/xamppfiles/bin/apachectl" && -x "${root}/xamppfiles/bin/mysql.server" ]]; then
        FOREIGN_KIND="xampp"
        FOREIGN_ROOT="$root"
        FOREIGN_APACHE="${root}/xamppfiles/bin/apachectl"
        FOREIGN_MYSQL="${root}/xamppfiles/bin/mysql.server"
        FOREIGN_PHP="${root}/xamppfiles/bin/php"
        FOREIGN_HTDOCS="${root}/xamppfiles/htdocs"
        return 0
    fi
    if [[ -x "${root}/lampp" && -d "${root}/apache" && -d "${root}/mysql" ]]; then
        FOREIGN_KIND="lampp"
        FOREIGN_ROOT="$root"
        FOREIGN_APACHE="${root}/lampp"
        FOREIGN_MYSQL="${root}/lampp"
        FOREIGN_PHP="${root}/bin/php"
        FOREIGN_HTDOCS="${root}/htdocs"
        return 0
    fi
    return 1
}

foreign_alias_for() {
    local leaf
    leaf=$(basename "${1%/}")
    printf '%s' "$leaf" | tr '[:upper:]' '[:lower:]' | sed -e 's/[^a-z0-9][^a-z0-9]*/_/g' -e 's/^_//' -e 's/_$//'
}

foreign_registry_lines() {
    [[ -f "$FOREIGN_REGISTRY" ]] && cat "$FOREIGN_REGISTRY"
    return 0
}

foreign_registry_field() {
    # foreign_registry_field <alias> <field-number>
    awk -F'\t' -v a="$1" -v f="$2" '$1==a {print $f; exit}' "$FOREIGN_REGISTRY" 2>/dev/null
}

foreign_registry_set() {
    # foreign_registry_set <alias> <path> <kind> <saved_apache> <saved_mariadb>
    local alias="$1" path="$2" kind="$3" sa="$4" sm="$5" tmp
    tmp=$(mktemp "${TMPDIR:-/tmp}/phpup-foreign.XXXXXX") || return 1
    {
        # Same leaf name in two places is legal; replacing by alias alone would
        # silently drop the other root's saved start types.
        foreign_registry_lines | awk -F'\t' -v a="$alias" -v p="$path" '!($1==a && $2==p)'
        printf '%s\t%s\t%s\t%s\t%s\n' "$alias" "$path" "$kind" "$sa" "$sm"
    } > "$tmp" && mv "$tmp" "$FOREIGN_REGISTRY" || return 1
    # An elevated switch must not leave the registry unreadable to the account that
    # will read it next: mktemp creates it 600, so a root-owned copy locks the user
    # out of their own config and every later `switch --to <alias>` says "Unknown
    # target". Hand it back to whoever invoked the sudo.
    if [[ $EUID -eq 0 && -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
        chown "$SUDO_USER" "$FOREIGN_REGISTRY" 2>/dev/null || true
    fi
}

foreign_active_path() {
    [[ -f "$FOREIGN_ACTIVE" ]] || return 0
    local p
    p=$(head -1 "$FOREIGN_ACTIVE" 2>/dev/null || true)
    printf '%s' "${p%/}"
}

foreign_active_set() {
    local path="${1%/}"
    [[ -z "$path" ]] && return 0
    printf '%s\n' "$path" > "$FOREIGN_ACTIVE" || return 1
    if [[ $EUID -eq 0 && -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
        chown "$SUDO_USER" "$FOREIGN_ACTIVE" 2>/dev/null || true
    fi
}

foreign_active_clear() {
    rm -f "$FOREIGN_ACTIVE" 2>/dev/null || true
}

foreign_registry_remove() {
    # foreign_registry_remove <path> — drop one root, keep the others.
    local path="$1" tmp
    [[ -z "$path" ]] && return 1
    tmp=$(mktemp "${TMPDIR:-/tmp}/phpup-foreign.XXXXXX") || return 1
    foreign_registry_lines | awk -F'\t' -v p="${path%/}" '$2!=p' > "$tmp" &&
        mv "$tmp" "$FOREIGN_REGISTRY" || return 1
    if [[ $EUID -eq 0 && -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
        chown "$SUDO_USER" "$FOREIGN_REGISTRY" 2>/dev/null || true
    fi
}

foreign_registry_clear_state() {
    # Drop the saved start types for one alias, keep it registered.
    local alias="$1" path kind tmp
    path=$(foreign_registry_field "$alias" 2)
    kind=$(foreign_registry_field "$alias" 3)
    [[ -z "$path" ]] && return 0
    foreign_registry_set "$alias" "$path" "$kind" "" ""
}

port_listener_pid() {
    # sudo -n FIRST, matching port_holder_label: a root-owned listener (phpup's
    # own httpd, or XAMPP started with sudo) is INVISIBLE to an unprivileged
    # lsof, so the plain form would report a busy port with no owner. A cached
    # credential makes this free; without one it refuses politely and we fall
    # back to the unprivileged probe.
    local port="$1" pid=""
    if [[ $EUID -ne 0 ]]; then
        pid=$(sudo -n lsof -nP -iTCP:"$port" -sTCP:LISTEN -t 2>/dev/null | head -1)
    fi
    if [[ -z "$pid" ]]; then
        pid=$(lsof -nP -iTCP:"$port" -sTCP:LISTEN -t 2>/dev/null | head -1)
    fi
    printf '%s' "$pid"
}

process_path_for_pid() {
    [[ -n "$1" ]] || return 1
    ps -p "$1" -o comm= 2>/dev/null | head -1
}

foreign_exe_running() {
    # <path> — is a process running with this executable?
    # The command line must START with the path: a `tail -f <path>` or a `grep <path>`
    # mentions the file without running it, and pgrep -f counted both. ps hands the path
    # to awk as data, so a directory containing regex metacharacters cannot break the
    # match either (pgrep treated the path as an ERE).
    local exe="$1"
    [[ -n "$exe" ]] || return 1
    ps -axo args= 2>/dev/null | awk -v p="$exe" '$0 == p || index($0, p " ") == 1 { found = 1 } END { exit !found }'
}

foreign_daemon_running() {
    # <root> <port> — is one of the foreign stack's own daemons alive?
    # Matched by the binary's PATH, because the owner may be a user we cannot see:
    # macOS runs Apache as root/daemon and MySQL as _mysql, so an unprivileged lsof
    # reports a busy port with no owner at all. Layouts differ: XAMPP on macOS keeps
    # mysqld in sbin/ while other builds keep it in bin/.
    local root="$1" port="$2" pat
    case "$port" in
        80)
            for pat in "${root}/xamppfiles/bin/httpd" "${root}/lampp/bin/httpd"; do
                foreign_exe_running "$pat" && return 0
            done ;;
        3306)
            for pat in "${root}/xamppfiles/sbin/mysqld" "${root}/xamppfiles/bin/mysqld" \
                       "${root}/lampp/sbin/mysqld" "${root}/lampp/bin/mysqld"; do
                foreign_exe_running "$pat" && return 0
            done ;;
    esac
    return 1
}

port_owner_kind() {
    # phpup | foreign | other | unknown | free
    local port="$1" root="$2" pid path
    tcp_port_listening "$port" || { printf 'free'; return; }

    # Our own stack first. On macOS the binaries live in the brew/ports prefix
    # rather than under BASE_DIR, and Apache runs as root so an unprivileged lsof
    # cannot see it at all. port_owner_active() is the authoritative path-pinned
    # check (the same one the restart path trusts), so ask it before guessing
    # from a listener path we may not even be able to read.
    if port_owner_active "$port"; then printf 'phpup'; return; fi

    pid=$(port_listener_pid "$port")
    path=""
    [[ -n "$pid" ]] && path=$(process_path_for_pid "$pid")

    # Only when the listener is genuinely invisible: ask the named stack whether one
    # of its own daemons is up. Without this the reverse switch could never attribute
    # a foreign root-owned stack and refused with exit 5 before doing anything.
    if [[ -z "$path" && -n "$root" ]] && foreign_daemon_running "$root" "$port"; then
        printf 'foreign'; return
    fi
    [[ -z "$path" ]] && { printf 'unknown'; return; }

    if [[ -n "$root" ]]; then
        case "$path" in
            "$root"/*) printf 'foreign'; return ;;
        esac
    fi
    # Belt and braces: a readable path under our own prefix is still ours.
    case "$path" in
        "${BASE_DIR}"/*) printf 'phpup'; return ;;
    esac
    if [[ -n "${BREW_PREFIX:-}" ]]; then
        case "$path" in
            "${BREW_PREFIX}"/*) printf 'phpup'; return ;;
        esac
    fi
    printf 'other'
}

foreign_versions() {
    local out
    FV_APACHE=""; FV_MARIADB=""; FV_PHP=""
    if [[ -x "${FOREIGN_ROOT}/xamppfiles/bin/httpd" ]]; then
        out=$("${FOREIGN_ROOT}/xamppfiles/bin/httpd" -v 2>/dev/null | head -1)
        FV_APACHE=$(printf '%s' "$out" | sed -n 's/.*Apache\/\([0-9.]*\).*/\1/p')
    fi
    # XAMPP ships mysqld in sbin/ on macOS and in bin/ on other layouts — check both,
    # otherwise the foreign stack's MySQL version silently reports as blank.
    local mysqld_bin
    for mysqld_bin in "${FOREIGN_ROOT}/xamppfiles/bin/mysqld" "${FOREIGN_ROOT}/xamppfiles/sbin/mysqld"; do
        [[ -x "$mysqld_bin" ]] || continue
        out=$("$mysqld_bin" --version 2>/dev/null | head -1)
        FV_MARIADB=$(printf '%s' "$out" | sed -n 's/.*Ver \([0-9.]*\)-MariaDB.*/\1/p')
        break
    done
    if [[ -x "$FOREIGN_PHP" ]]; then
        FV_PHP=$("$FOREIGN_PHP" -r 'echo PHP_VERSION;' 2>/dev/null | head -1)
    fi
}

start_foreign_stack() {
    case "$FOREIGN_KIND" in
        xampp)
            # startapache/startmysql, never bare 'start': that also brings up
            # ProFTPD, which nobody asked for.
            sudo "${FOREIGN_ROOT}/xamppfiles/xampp" startapache >/dev/null 2>&1
            sleep 2
            sudo "${FOREIGN_ROOT}/xamppfiles/xampp" startmysql >/dev/null 2>&1
            ;;
        lampp)
            sudo "${FOREIGN_ROOT}/lampp" startapache >/dev/null 2>&1
            sleep 2
            sudo "${FOREIGN_ROOT}/lampp" startmysql >/dev/null 2>&1
            ;;
    esac
}

foreign_listener_paths() {
    # port<TAB>pid<TAB>path for the two ports we care about.
    local port pid path
    for port in 80 3306; do
        tcp_port_listening "$port" || continue
        pid=$(port_listener_pid "$port")
        [[ -z "$pid" ]] && { printf '%s\t\t\n' "$port"; continue; }
        path=$(process_path_for_pid "$pid")
        printf '%s\t%s\t%s\n' "$port" "$pid" "$path"
    done
}

stop_foreign_stack() {
    # Graceful first, then only the listeners whose path is under this root.
    case "$FOREIGN_KIND" in
        xampp)
            sudo "${FOREIGN_ROOT}/xamppfiles/xampp" stopapache >/dev/null 2>&1
            sudo "${FOREIGN_ROOT}/xamppfiles/xampp" stopmysql >/dev/null 2>&1
            ;;
        lampp)
            sudo "${FOREIGN_ROOT}/lampp" stopapache >/dev/null 2>&1
            sudo "${FOREIGN_ROOT}/lampp" stopmysql >/dev/null 2>&1
            ;;
    esac
    sleep 2

    FOREIGN_UNTOUCHABLE=""
    local port pid path
    while IFS=$'\t' read -r port pid path; do
        [[ -z "$port" ]] && continue
        tcp_port_listening "$port" || continue
        if [[ -z "$pid" || -z "$path" ]]; then
            FOREIGN_UNTOUCHABLE="${FOREIGN_UNTOUCHABLE}${FOREIGN_UNTOUCHABLE:+, }port $port"
            continue
        fi
        case "$path" in
            "$FOREIGN_ROOT"/*) sudo kill -TERM "$pid" 2>/dev/null || true ;;
        esac
    done <<< "$(foreign_listener_paths)"
    sleep 1
}

foreign_launchd_plists() {
    # XAMPP's autostart is user-created, so labels vary wildly. Find by PATH.
    [[ -d /Library/LaunchDaemons ]] || return 0
    grep -l -F "$FOREIGN_ROOT" /Library/LaunchDaemons/*.plist 2>/dev/null || true
}

foreign_launchd_disable() {
    local plist
    while IFS= read -r plist; do
        [[ -z "$plist" ]] && continue
        sudo launchctl bootout system "$plist" >/dev/null 2>&1 \
            || sudo launchctl unload -w "$plist" >/dev/null 2>&1 || true
    done <<< "$(foreign_launchd_plists)"
}

switch_json_array() {
    local out="" line
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        out="${out:+$out,}\"$(json_escape "$line")\""
    done <<< "${1:-}"
    printf '[%s]' "$out"
}

switch_ports_json() {
    local port kind owner sep=""
    printf '{'
    for port in 80 3306; do
        kind=$(port_owner_kind "$port" "$FOREIGN_ROOT")
        owner=""
        [[ "$kind" != "free" ]] && owner=$(port_holder_label "$port" 2>/dev/null || true)
        printf '%s"%s":{"state":"%s","owner":%s}' "$sep" "$port" "$kind" "$(jstr "$owner")"
        sep=","
    done
    printf '}'
}

switch_stack_json() {
    local alias="$1"
    foreign_versions
    printf '{"alias":%s,"path":%s,"kind":%s,"apache":{"version":%s,"port":80},"mariadb":{"version":%s,"port":3306},"php":%s,"htdocs":%s}' \
        "$(jstr "$alias")" "$(jstr "$FOREIGN_ROOT")" "$(jstr "$FOREIGN_KIND")" \
        "$(jstr "$FV_APACHE")" "$(jstr "$FV_MARIADB")" "$(jstr "$FV_PHP")" "$(jstr "$FOREIGN_HTDOCS")"
}

emit_switch_payload() {
    # `to` is always a string and `stack` always an array, so a client parsing both
    # platforms sees one shape: phpup.ps1 emits "" and [], and null for neither.
    # `ports` stays nullable on both (it is absent on a usage error).
    local stack_json="${SW_STACK:-}"
    [[ -z "$stack_json" || "$stack_json" == "null" ]] && stack_json='[]'
    local active_path="" active=""
    active_path=$(foreign_active_path)
    if [[ -n "$active_path" ]]; then
        active=$(foreign_alias_for "$active_path")
    fi
    printf '{"schema":1,"ok":%s,"code":%s,"action":"switch","to":"%s","active":%s,"active_path":%s,"dry_run":%s,"changed":%s,"stack":%s,"ports":%s,"steps":%s,"warnings":%s,"errors":%s}\n' \
        "$(jbool "${SW_OK:-0}")" "$(jstr "${SW_CODE:-}")" "$(json_escape "${SW_TO:-}")" \
        "$(if [[ -n "$active" ]]; then printf '"%s"' "$(json_escape "$active")"; else printf 'null'; fi)" \
        "$(if [[ -n "$active_path" ]]; then printf '"%s"' "$(json_escape "$active_path")"; else printf 'null'; fi)" \
        "$(jbool "${SW_DRY:-0}")" "$(jbool "${SW_CHANGED:-0}")" \
        "$stack_json" "${SW_PORTS:-null}" \
        "$(switch_json_array "${SW_STEPS:-}")" "$(switch_json_array "${SW_WARN:-}")" "$(switch_json_array "${SW_ERR:-}")" >&3
}

switch_wait_ports() {
    # switch_wait_ports <listening|free> <timeout> <port...>
    local want="$1" timeout="$2"; shift 2
    local i port ok
    for ((i = 0; i < timeout; i++)); do
        ok=1
        for port in "$@"; do
            if [[ "$want" == "listening" ]]; then
                tcp_port_listening "$port" || { ok=0; break; }
            else
                tcp_port_listening "$port" && { ok=0; break; }
            fi
        done
        [[ $ok -eq 1 ]] && return 0
        sleep 1
    done
    return 1
}

switch_elevation_ok() {
    # Interactive callers can answer a sudo prompt; JSON callers cannot.
    [[ $EUID -eq 0 ]] && return 0
    [[ $CLI_JSON -eq 1 ]] && { sudo -n true 2>/dev/null; return $?; }
    return 0
}


# ---- Main Entry Point ---------------------------------------
# ============================================================
#  CLI — machine-readable status + non-interactive control
# ============================================================
# Contract: .junk/cli-contract.md. In CLI mode fd3 keeps the real stdout for
# the payload; everything else (all print_* helpers, sudo chatter) goes to
# stderr, so nothing extra needs silencing.

CLI_MODE=0
CLI_JSON=0
CLI_FAST=0
CLI_QUIET=0
CLI_WATCH=0
CLI_VERB=""
CLI_EXIT=0
CLI_WARNINGS=""
CLI_TO=""
CLI_PATH=""
CLI_PATH_SET=0
CLI_DRY=0
CLI_LIST=0
CLI_ADD=0
CLI_REMOVE=0

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

jstr() {
    if [[ -n "$1" ]]; then
        printf '"%s"' "$(json_escape "$1")"
    else
        printf 'null'
    fi
}

jbool() {
    [[ "$1" == "1" ]] && printf 'true' || printf 'false'
}

iso_now() {
    local d base off
    d=$(date "+%Y-%m-%dT%H:%M:%S%z")
    base="${d%?????}"
    off="${d: -5}"
    printf '%s%s:%s' "$base" "${off:0:3}" "${off:3:2}"
}

script_version() {
    # Usually streamed (source <(curl ...)), so no file to grep: literal.
    printf '%s\n' "$PHPUP_VERSION"
}

stack_pids() {
    # Echo the PIDs matching the pattern(s) that belong to the ACTIVE backend.
    # apt services are ours by definition (no prefix to match); brew/MacPorts
    # pin to the active prefix so a coexisting stack is never claimed.
    local flag="$1"; shift
    local prefix="$PORT_PREFIX"
    [[ $USE_PORTS == 1 ]] || prefix="$BREW_PREFIX"
    local pat pid
    for pat in "$@"; do
        for pid in $(pgrep "$flag" "$pat" 2>/dev/null); do
            if [[ $USE_APT == 1 || ${USE_PACMAN:-0} == 1 ]]; then
                printf '%s\n' "$pid"
                continue
            fi
            [[ -n "$prefix" ]] || continue
            ps -o command= -p "$pid" 2>/dev/null | grep -qF "$prefix" && printf '%s\n' "$pid"
        done
    done | sort -u
}

pids_json() {
    local out
    out=$(tr '\n' ' ' | sed 's/ *$//; s/  */,/g')
    printf '[%s]' "$out"
}

svc_running_flag() {
    if is_service_running "$1"; then printf '1'; else printf '0'; fi
}

apache_proc_name() {
    # Debian/Ubuntu ship the binary as apache2; Arch/Omarchy, brew and MacPorts use httpd.
    if [[ $USE_APT == 1 ]]; then printf 'apache2'; else printf 'httpd'; fi
}

service_names() {
    if [[ $USE_APT == 1 ]]; then
        printf 'apache2 mariadb'
    elif [[ ${USE_PACMAN:-0} == 1 ]]; then
        printf 'httpd mariadb'
    elif [[ $USE_PORTS == 1 ]]; then
        printf 'apache2 %s' "$MARIADB_PORT"
    else
        printf 'httpd mariadb'
    fi
}

services_registered_state() {
    # Sets SVC_APACHE_REG, SVC_MARIADB_REG, SVC_AUTOSTART (1/0).
    SVC_APACHE_REG=0
    SVC_MARIADB_REG=0
    SVC_AUTOSTART=0
    if [[ $USE_APT == 1 || ${USE_PACMAN:-0} == 1 ]]; then
        local apache_unit="apache2"
        [[ ${USE_PACMAN:-0} == 1 ]] && apache_unit="httpd"
        systemctl list-unit-files --no-legend "${apache_unit}.service" 2>/dev/null | grep -q . && SVC_APACHE_REG=1
        systemctl list-unit-files --no-legend mariadb.service 2>/dev/null | grep -q . && SVC_MARIADB_REG=1
        if [[ $SVC_APACHE_REG == 1 && $SVC_MARIADB_REG == 1 ]]; then
            if [[ "$(systemctl is-enabled "$apache_unit" 2>/dev/null)" == "enabled" ]] \
               && [[ "$(systemctl is-enabled mariadb 2>/dev/null)" == "enabled" ]]; then
                SVC_AUTOSTART=1
            fi
        fi
    elif [[ $USE_PORTS == 1 ]]; then
        [[ -f "/Library/LaunchDaemons/org.macports.apache2.plist" ]] && SVC_APACHE_REG=1
        [[ -f "/Library/LaunchDaemons/org.macports.${MARIADB_PORT}-server.plist" ]] && SVC_MARIADB_REG=1
        [[ $SVC_APACHE_REG == 1 && $SVC_MARIADB_REG == 1 ]] && SVC_AUTOSTART=1
    else
        [[ -f "$HOME/Library/LaunchAgents/homebrew.mxcl.httpd.plist" ]] && SVC_APACHE_REG=1
        [[ -f "$HOME/Library/LaunchAgents/homebrew.mxcl.mariadb.plist" ]] && SVC_MARIADB_REG=1
        [[ $SVC_APACHE_REG == 1 && $SVC_MARIADB_REG == 1 ]] && SVC_AUTOSTART=1
    fi
    SVC_REGISTERED=0
    [[ $SVC_APACHE_REG == 1 && $SVC_MARIADB_REG == 1 ]] && SVC_REGISTERED=1
}

pma_path() {
    if [[ $USE_APT == 1 ]]; then
        printf '/usr/share/phpmyadmin'
    elif [[ ${USE_PACMAN:-0} == 1 ]]; then
        if [[ -f /usr/share/phpmyadmin/index.php && -f /usr/share/phpmyadmin/phpup-version.txt ]]; then
            printf '/usr/share/phpmyadmin'
        elif [[ -f /usr/share/webapps/phpMyAdmin/index.php ]]; then
            printf '/usr/share/webapps/phpMyAdmin'
        else
            printf '/usr/share/phpmyadmin'
        fi
    elif [[ $USE_PORTS == 1 ]]; then
        printf '%s' "$PMA_DIR"
    else
        printf '%s/share/phpmyadmin' "$BREW_PREFIX"
    fi
}

maria_log_path() {
    if [[ $USE_PORTS == 1 ]]; then
        printf '%s/var/log/%s/mariadb_error.log' "$PORT_PREFIX" "$MARIADB_PORT"
    else
        printf '%s/mariadb_error.log' "$LOGS_DIR"
    fi
}

add_warning() {
    local entry
    entry=$(printf '{"code":%s,"component":%s,"message":%s}' "$(jstr "$1")" "$(jstr "$2")" "$(jstr "$3")")
    if [[ -z "$CLI_WARNINGS" ]]; then
        CLI_WARNINGS="$entry"
    else
        CLI_WARNINGS="$CLI_WARNINGS,$entry"
    fi
}

build_cli_status_json() {
    # Prints the status payload on stdout. Also leaves the summary values in
    # CLI_* globals so the human renderer does not have to re-parse JSON
    # (json_get is a flat, first-match parser and cannot walk components).
    refresh_website_root
    local os_name="linux"
    [[ "$OSTYPE" == darwin* ]] && os_name="darwin"
    local backend="brew"
    [[ $USE_APT == 1 ]] && backend="apt"
    [[ ${USE_PACMAN:-0} == 1 ]] && backend="pacman"
    [[ $USE_PORTS == 1 ]] && backend="ports"

    # config.json first: install/update write versions from the live system,
    # and probing on the MacPorts backend means httpd -v plus php -r spawns.
    local install_path="$BASE_DIR"
    local cfg_apache="" cfg_maria="" cfg_php="" cfg_pma=""
    if [[ -f "$CONFIG_FILE" ]]; then
        local cfg ci
        cfg=$(cat "$CONFIG_FILE" 2>/dev/null)
        ci=$(json_get "$cfg" "install_path")
        [[ -n "$ci" ]] && install_path="$ci"
        cfg_apache=$(json_get "$cfg" "apache_version")
        cfg_maria=$(json_get "$cfg" "mariadb_version")
        cfg_php=$(json_get "$cfg" "php_version")
        cfg_pma=$(json_get "$cfg" "phpmyadmin_version")
    fi

    local v_apache="${cfg_apache:-$APACHE_VERSION}"
    local v_maria="${cfg_maria:-$MARIADB_VERSION}"
    local v_php="${cfg_php:-$PHP_VERSION}"
    local v_pma="${cfg_pma:-$PHPMYADMIN_VERSION}"

    local state="absent"
    if [[ $STACK == 1 ]]; then
        state="complete"
    elif [[ $APACHE == 1 || $MARIADB == 1 || $PHP == 1 || $PHPMYADMIN == 1 ]]; then
        state="partial"
    fi

    local apache_run maria_run php_run php_run_null=0
    apache_run=$(svc_running_flag apache)
    maria_run=$(svc_running_flag mariadb)
    php_run=0
    if php_via_apache; then
        php_run_null=1
    else
        php_run=$(svc_running_flag php)
    fi

    local mode="none"
    if [[ $apache_run == 1 || $maria_run == 1 || $php_run == 1 ]]; then
        mode="service"
    fi

    services_registered_state
    local apache_svc_name maria_svc_name
    read -r apache_svc_name maria_svc_name <<< "$(service_names)"

    # ---- Ports ----
    local ports_json="" port is_up ours owner apache_ports="" maria_ports=""
    for port in 80 3306; do
        is_up=0
        ours=0
        owner=""
        if tcp_port_listening "$port"; then
            is_up=1
            if port_owner_active "$port"; then
                ours=1
                if [[ "$port" == "80" ]]; then
                    owner="$(apache_proc_name) (phpup)"
                    apache_ports="80"
                else
                    owner="mariadbd (phpup)"
                    maria_ports="3306"
                fi
            else
                owner=$(port_holder_label "$port" 2>/dev/null)
            fi
        fi
        local entry
        entry=$(printf '{"port":%s,"listening":%s,"ours":%s,"owner":%s}' \
            "$port" "$(jbool "$is_up")" "$(jbool "$ours")" "$(jstr "$owner")")
        ports_json="${ports_json:+$ports_json,}$entry"
    done

    # ---- Warnings ----
    CLI_WARNINGS=""
    local p
    for p in 80 3306; do
        if tcp_port_listening "$p" && ! port_owner_active "$p"; then
            if [[ $p == 80 ]]; then
                add_warning "port_conflict" "apache" "Port $p is held by $(port_holder_label "$p" 2>/dev/null) — phpup cannot start this component"
            else
                add_warning "port_conflict" "mariadb" "Port $p is held by $(port_holder_label "$p" 2>/dev/null) — phpup cannot start this component"
            fi
        fi
    done
    [[ $state == "partial" ]] && add_warning "stack_partial" "" "The stack is partially installed"
    if [[ $apache_run == 1 || $maria_run == 1 ]] && [[ $SVC_REGISTERED == 0 ]]; then
        add_warning "services_not_registered" "" "Not registered with the platform service manager (no auto-start on boot)"
    fi
    if [[ $PHP == 1 ]] && ! command -v php &>/dev/null; then
        add_warning "php_not_on_path" "php" "php is not on PATH"
    fi

    local sapi="null"
    if [[ $PHP == 1 ]]; then
        if php_via_apache; then sapi='"apache2handler"'; else sapi='"fpm"'; fi
    fi

    local cli_on_path=0
    command -v php &>/dev/null && cli_on_path=1

    local php_running="null"
    [[ $php_run_null == 0 ]] && php_running=$(jbool "$php_run")

    local pma_url="http://localhost/phpmyadmin"
    local distro="${OS_DISTRO:-} ${OS_VERSION:-}"
    distro="${distro# }"
    distro="${distro% }"

    local apache_pids_json maria_pids_json php_pids_json
    if [[ $apache_run == 1 ]]; then
        apache_pids_json=$(stack_pids -x "$(apache_proc_name)" | pids_json)
    else
        apache_pids_json="[]"
    fi
    if [[ $maria_run == 1 ]]; then
        maria_pids_json=$(stack_pids -x mariadbd mysqld | pids_json)
    else
        maria_pids_json="[]"
    fi
    if [[ $php_run == 1 ]]; then
        php_pids_json=$(stack_pids -f '(^|/)php-fpm' | pids_json)
    else
        php_pids_json="[]"
    fi

    local apache_ports_json="[]" maria_ports_json="[]"
    [[ -n "$apache_ports" ]] && apache_ports_json="[\"$apache_ports\"]"
    [[ -n "$maria_ports" ]] && maria_ports_json="[\"$maria_ports\"]"

    # Globals for the human renderer (this function runs in the caller's shell).
    CLI_STATE="$state"
    CLI_INSTALL_PATH="$install_path"
    CLI_SVCMODE="$mode"
    CLI_REGISTERED="$SVC_REGISTERED"
    CLI_AUTOSTART="$SVC_AUTOSTART"
    CLI_APACHE_VER="$v_apache"
    CLI_MARIA_VER="$v_maria"
    CLI_PHP_VER="$v_php"
    CLI_PMA_VER="$v_pma"
    CLI_APACHE_RUN="$apache_run"
    CLI_MARIA_RUN="$maria_run"
    CLI_PHP_RUN="$php_run"
    CLI_PHP_RUN_NULL="$php_run_null"
    CLI_PMA_URL="$pma_url"

    printf '{"schema":1,"generated_at":%s,"phpup":{"version":%s,"script":"sh"},' \
        "$(jstr "$(iso_now)")" "$(jstr "$(script_version)")"
    printf '"platform":{"os":"%s","arch":%s,"backend":"%s","distro":%s},' \
        "$os_name" "$(jstr "$ARCH")" "$backend" "$(jstr "$distro")"
    printf '"install":{"path":%s,"state":"%s","config_file":%s},' \
        "$(jstr "$install_path")" "$state" "$(jstr "$CONFIG_FILE")"
    printf '"services":{"mode":"%s","registered":%s,"autostart":%s,"items":[' \
        "$mode" "$(jbool "$SVC_REGISTERED")" "$(jbool "$SVC_AUTOSTART")"
    printf '{"name":"%s","registered":%s,"enabled":%s},' \
        "$apache_svc_name" "$(jbool "$SVC_APACHE_REG")" "$(jbool "$SVC_APACHE_REG")"
    printf '{"name":"%s","registered":%s,"enabled":%s}]},' \
        "$maria_svc_name" "$(jbool "$SVC_MARIADB_REG")" "$(jbool "$SVC_MARIADB_REG")"

    printf '"components":{'
    printf '"apache":{"installed":%s,"version":%s,"running":%s,"pids":%s,"ports":%s,"service":%s,"owned_by_phpup":%s,"notes":null},' \
        "$(jbool "$APACHE")" "$(jstr "$v_apache")" "$(jbool "$apache_run")" "$apache_pids_json" \
        "$apache_ports_json" "$(jstr "$apache_svc_name")" "$(jbool "$apache_run")"
    printf '"php":{"installed":%s,"version":%s,"label":%s,"prerelease":false,"running":%s,"pids":%s,"ports":[],"sapi":%s,"cli_on_path":%s,"series_floor":%s,"notes":null,"version_source":"config"},' \
        "$(jbool "$PHP")" "$(jstr "$v_php")" "$(jstr "$v_php")" "$php_running" "$php_pids_json" \
        "$sapi" "$(jbool "$cli_on_path")" "$(jstr "$PHP_MIN_SERIES")"
    printf '"mariadb":{"installed":%s,"version":%s,"running":%s,"pids":%s,"ports":%s,"service":%s,"owned_by_phpup":%s,"notes":null},' \
        "$(jbool "$MARIADB")" "$(jstr "$v_maria")" "$(jbool "$maria_run")" "$maria_pids_json" \
        "$maria_ports_json" "$(jstr "$maria_svc_name")" "$(jbool "$maria_run")"
    printf '"phpmyadmin":{"installed":%s,"version":%s,"running":null,"pids":[],"ports":[],"url":%s,"notes":null}},' \
        "$(jbool "$PHPMYADMIN")" "$(jstr "$v_pma")" "$(jstr "$pma_url")"

    local phpinfo_url=""
    [[ $DOC_ROOT == "$DEFAULT_DOC_ROOT" ]] && phpinfo_url="http://localhost/phpinfo.php"
    printf '"urls":{"root":"http://localhost/","phpmyadmin":%s,"phpinfo":%s},' \
        "$(jstr "$pma_url")" "$(jstr "$phpinfo_url")"
    printf '"paths":{"www":%s,"logs":%s,"downloads":%s},' \
        "$(jstr "$DOC_ROOT")" "$(jstr "$LOGS_DIR")" "$(jstr "${BASE_DIR}/downloads")"
    printf '"logs":{"apache_error":%s,"apache_access":%s,"php_errors":%s,"mariadb_error":%s},' \
        "$(jstr "${LOGS_DIR}/apache_error.log")" "$(jstr "${LOGS_DIR}/apache_access.log")" \
        "$(jstr "${LOGS_DIR}/php_errors.log")" "$(jstr "$(maria_log_path)")"
    printf '"prerequisites":null,"ports":[%s],"warnings":[%s],"errors":[]}' \
        "$ports_json" "$CLI_WARNINGS"
    printf '\n'
}

cli_human_status() {
    printf 'phpup %s | %s %s | %s | %s\n' \
        "$(script_version)" "$(uname -s | tr '[:upper:]' '[:lower:]')" "$ARCH" "$CLI_STATE" "$CLI_INSTALL_PATH" >&3
    printf 'Services: %s | registered: %s | autostart: %s\n' \
        "$CLI_SVCMODE" \
        "$([[ $CLI_REGISTERED == 1 ]] && echo true || echo false)" \
        "$([[ $CLI_AUTOSTART == 1 ]] && echo true || echo false)" >&3
    printf '\n' >&3
    printf 'apache      %-10s %s\n' "$CLI_APACHE_VER" "$([[ $CLI_APACHE_RUN == 1 ]] && echo running || echo stopped)" >&3
    if [[ $CLI_PHP_RUN_NULL == 1 ]]; then
        printf 'php         %-10s served by apache\n' "$CLI_PHP_VER" >&3
    else
        printf 'php         %-10s %s\n' "$CLI_PHP_VER" "$([[ $CLI_PHP_RUN == 1 ]] && echo running || echo stopped)" >&3
    fi
    printf 'mariadb     %-10s %s\n' "$CLI_MARIA_VER" "$([[ $CLI_MARIA_RUN == 1 ]] && echo running || echo stopped)" >&3
    printf 'phpmyadmin  %-10s %s\n' "$CLI_PMA_VER" "$CLI_PMA_URL" >&3
    printf 'Website root: %s\n' "$DOC_ROOT" >&3
}

cmd_cli_status() {
    if [[ $CLI_WATCH -gt 0 ]]; then
        # One process, one NDJSON line per interval: process startup would
        # otherwise dominate every poll.
        while true; do
            build_cli_status_json >&3
            sleep "$CLI_WATCH"
        done
    fi
    if [[ $CLI_JSON == 1 ]]; then
        build_cli_status_json >&3
    elif [[ $CLI_QUIET == 0 ]]; then
        build_cli_status_json >/dev/null
        cli_human_status
    fi
    CLI_EXIT=0
}

cmd_cli_version() {
    if [[ $CLI_JSON == 1 ]]; then
        printf '{"schema":1,"version":%s,"script":"sh"}\n' "$(jstr "$(script_version)")" >&3
    elif [[ $CLI_QUIET == 0 ]]; then
        printf 'phpup %s (phpup.sh)\n' "$(script_version)" >&3
    fi
    CLI_EXIT=0
}

refresh_website_root() {
    APACHE_ROOT_CONF=""
    APACHE_ROOT_SERVICE=""
    if [[ $USE_APT == 1 ]]; then
        APACHE_ROOT_CONF=/etc/apache2/sites-available/000-default.conf
        APACHE_ROOT_CTL=apache2ctl
        APACHE_ROOT_SERVICE=apache2
    elif [[ $USE_PACMAN == 1 ]]; then
        APACHE_ROOT_CONF=/etc/httpd/conf/httpd.conf
        APACHE_ROOT_CTL=apachectl
        APACHE_ROOT_SERVICE=httpd
    elif [[ $USE_PORTS == 1 ]]; then
        APACHE_ROOT_CONF="$PORT_PREFIX/etc/apache2/httpd.conf"
        APACHE_ROOT_CTL="$PORT_PREFIX/sbin/apachectl"
    elif [[ -n "$BREW_PREFIX" ]]; then
        APACHE_ROOT_CONF="$BREW_PREFIX/etc/httpd/httpd.conf"
        APACHE_ROOT_CTL="$BREW_PREFIX/bin/apachectl"
    fi

    DOC_ROOT="$DEFAULT_DOC_ROOT"
    [[ -r "$APACHE_ROOT_CONF" ]] || return 0
    local root
    root=$(website_root_config "$APACHE_ROOT_CONF") || return 0
    # A stock config can be restored by a package reinstall even when
    # config.json still exists. Keep the installer on its setup path.
    if ! grep -Fxq '# phpup website root' "$APACHE_ROOT_CONF"; then
        case "$root" in
            /var/www/html|/srv/http|"$BREW_PREFIX/var/www"|"$PORT_PREFIX/www/apache2/html") return 0 ;;
        esac
    fi
    DOC_ROOT="$root"
}

# Read or rewrite the DocumentRoot and its matching Directory grant.
website_root_config() {
    PHPUP_NEW_ROOT="${2:-}" awk '
        function path(value) {
            sub(/^[[:space:]]+/, "", value)
            sub(/[[:space:]]+$/, "", value)
            sub(/^"/, "", value)
            sub(/"$/, "", value)
            if (value != "/") sub(/\/+$/, "", value)
            return value
        }
        {
            lines[NR] = $0
            if ($0 == "# phpup website root") managed = 1
            if (tolower($1) == "documentroot") {
                root = $0
                sub(/^[[:space:]]*[^[:space:]]+/, "", root)
                root = path(root)
                root_line = NR
                roots++
            }
        }
        END {
            if (roots != 1 || substr(root, 1, 1) != "/") exit 1
            destination = ENVIRON["PHPUP_NEW_ROOT"]
            if (destination == "") {
                print root
                exit
            }
            for (i = 1; i <= NR; i++) {
                line = lines[i]
                if (tolower(line) ~ /^[[:space:]]*<directory[[:space:]].*>[[:space:]]*$/) {
                    sub(/^[[:space:]]*<[^[:space:]]+/, "", line)
                    sub(/>[[:space:]]*$/, "", line)
                    directory = path(line)
                    if (directory == root) {
                        grants++
                        grant_line = i
                    } else if (directory == destination) {
                        exit 1
                    }
                }
            }
            if (grants != 1) exit 1
            for (i = grant_line + 1; i <= NR; i++) {
                if (tolower(lines[i]) ~ /^[[:space:]]*<\/directory>[[:space:]]*$/) break
                if (tolower(lines[i]) ~ /^[[:space:]]*allowoverride[[:space:]]+none[[:space:]]*$/) {
                    sub(/[^[:space:]].*$/, "AllowOverride All", lines[i])
                }
            }
            if (i > NR) exit 1
            if (root != destination) {
                match(lines[root_line], /^[[:space:]]*/)
                lines[root_line] = substr(lines[root_line], 1, RLENGTH) "DocumentRoot \"" destination "\""
                match(lines[grant_line], /^[[:space:]]*/)
                lines[grant_line] = substr(lines[grant_line], 1, RLENGTH) "<Directory \"" destination "\">"
            }
            for (i = 1; i <= NR; i++) {
                if (i == root_line && !managed) print "# phpup website root"
                print lines[i]
            }
        }
    ' "$1"
}

# Replace the file atomically, retaining its owner and permissions.
replace_website_root_config() {
    "$@" sh -c '
        file=$1
        stage=$(mktemp "$file.phpup.XXXXXXXX") || exit 1
        trap '\''rm -f "$stage"'\'' EXIT
        [ ! -L "$file" ] && cp -p "$file" "$stage" &&
            cat > "$stage" && mv -f "$stage" "$file"
    ' sh "$APACHE_ROOT_CONF"
}

apply_website_root() (
    local destination="$1" work
    local -a elevate=(sudo) reload=("$APACHE_ROOT_CTL" graceful)
    [[ $CLI_JSON == 1 ]] && elevate=(sudo -n)
    [[ $EUID == 0 ]] && elevate=()
    [[ -n "$APACHE_ROOT_SERVICE" ]] && reload=(systemctl reload "$APACHE_ROOT_SERVICE")
    work="$BASE_DIR/.website-root-change"
    if ! (umask 077; mkdir "$work"); then
        print_err "Could not acquire the website-root configuration lock: $work"
        return 1
    fi
    trap 'rm -rf "$work"' EXIT

    cp "$APACHE_ROOT_CONF" "$work/original" || return 1
    if ! website_root_config "$work/original" "$destination" > "$work/updated"; then
        print_err "Expected one DocumentRoot and one matching Directory block in $APACHE_ROOT_CONF."
        return 1
    fi
    cmp -s "$work/original" "$APACHE_ROOT_CONF" || return 1
    cmp -s "$work/original" "$work/updated" && return 0
    replace_website_root_config "${elevate[@]}" < "$work/updated" || return 1
    local reload_attempted=0
    if "${elevate[@]}" "$APACHE_ROOT_CTL" configtest; then
        is_service_running apache || return 0
        reload_attempted=1
        "${elevate[@]}" "${reload[@]}" && return 0
    fi
    if replace_website_root_config "${elevate[@]}" < "$work/original"; then
        print_err "Apache rejected the change. Restored $APACHE_ROOT_CONF."
        if [[ $reload_attempted == 1 ]] && ! "${elevate[@]}" "${reload[@]}"; then
            print_err "Could not reload Apache with the restored configuration."
        fi
    else
        trap - EXIT
        print_err "Could not restore $APACHE_ROOT_CONF. Original configuration: $work/original"
    fi
    return 1
)

cmd_cli_website_root() {
    local code=ok message="" destination="$CLI_PATH"
    CLI_EXIT=0
    if [[ $CLI_DRY == 1 ]]; then
        CLI_EXIT=2; code=unsupported_flag
        message="The website-root command accepts --path, --json and --quiet."
    elif [[ $CLI_PATH_SET == 1 ]]; then
        if [[ "$destination" == /* && "$destination" != *[[:cntrl:]]* ]]; then
            destination=$(cd -P -- "$destination" 2>/dev/null && printf '%s.' "$PWD") || destination=""
            destination="${destination%.}"
        fi
        case "$destination" in
            /|*\"*|*\\*|*'$'*|*'*'*|*'?'*|*'['*|*[[:cntrl:]]*) destination="" ;;
        esac
        if [[ "$destination" != /* || ! -d "$destination" ]]; then
            CLI_EXIT=2; code=invalid_path
            message="Pass an existing absolute website directory with --path."
        elif [[ ! -f "$CONFIG_FILE" || ! -r "$APACHE_ROOT_CONF" ]]; then
            CLI_EXIT=3; code=not_installed
            message="Install the phpup stack before changing its website root."
        elif ! switch_elevation_ok; then
            CLI_EXIT=4; code=elevation_required
            message="Administrator privileges are required to configure Apache."
        elif apply_website_root "$destination"; then
            DOC_ROOT="$destination"
        else
            CLI_EXIT=1; code=configuration_failed
            message="Could not set the Apache website root."
        fi
    fi
    if [[ $CLI_JSON == 1 ]]; then
        printf '{"schema":1,"ok":%s,"code":%s,"path":%s,"message":%s}\n' \
            "$(jbool "$((CLI_EXIT == 0))")" "$(jstr "$code")" "$(jstr "$DOC_ROOT")" "$(jstr "$message")" >&3
    elif [[ $CLI_EXIT != 0 ]]; then
        print_err "$message"
    elif [[ $CLI_QUIET == 0 ]]; then
        printf '%s\n' "$DOC_ROOT" >&3
    fi
}

cmd_dashboard_website_root() {
    local CLI_PATH CLI_PATH_SET=1
    printf 'Current website root: %s\n' "$DOC_ROOT"
    read -r -p 'New absolute path (Enter to cancel): ' CLI_PATH || return
    [[ -n "$CLI_PATH" ]] || return 0
    cmd_cli_website_root 3>&1
    read -r -p 'Press Enter to return to the dashboard...'
}

cmd_cli_service() {
    local action="${1:-}" component="${2:-}" unit slot port=""
    if [[ $# != 2 || ( "$action" != start && "$action" != stop ) ]]; then
        print_err "Usage: phpup.sh service start|stop apache|php|mariadb"
        return 2
    fi
    if [[ ${USE_PACMAN:-0} != 1 ]]; then
        print_err "Individual service control requires the pacman backend."
        return 1
    fi

    case "$component" in
        apache) unit=httpd; port=80 ;;
        mariadb) unit=mariadb; port=3306 ;;
        php)
            slot=$(fpm_active_version) || { print_err "PHP-FPM is not installed."; return 3; }
            unit=$(fpm_unit_name "$slot")
            ;;
        *) print_err "Unknown service: $component"; return 2 ;;
    esac

    if [[ $(systemctl show "$unit.service" --property=LoadState --value) != loaded ]]; then
        print_err "$unit.service could not be loaded."
        return 3
    fi
    if [[ "$action" == start && -n "$port" ]] && tcp_port_listening "$port" && ! port_owner_active "$port"; then
        print_err "Port $port is already held by another stack."
        return 5
    fi
    sudo systemctl "$action" "$unit.service" || return 1
    print_ok "$unit.service: $action complete."
}

cmd_cli_apps() {
    local directory name public entry count=0 separator=""
    [[ $CLI_JSON == 1 ]] && printf '{"schema":1,"apps":[' >&3
    for directory in "$DOC_ROOT"/*; do
        [[ -d "$directory" ]] || continue
        name="${directory##*/}"
        [[ "$name" != .* && "$name" != *[[:cntrl:]]* && ${#name} -le 255 ]] || continue
        public=false
        entry=""
        if [[ -f "$directory/index.php" || -f "$directory/index.html" ]]; then
            :
        elif [[ -f "$directory/index.htm" ]]; then
            entry=index.htm
        else
            [[ -f "$directory/public/index.php" || -f "$directory/public/index.html" || -f "$directory/public/index.htm" ]] || continue
            if [[ ! -f "$directory/public/index.php" && ! -f "$directory/public/index.html" ]]; then
                entry=index.htm
            fi
            # Recognize rules that route the launch URL, including Trongate's
            # catch-all. A rule for assets alone does not route the entry point.
            if ! awk -v entry="$entry" '
                tolower($1) == "rewriterule" {
                    target = $3
                    sub(/^\.\//, "", target)
                    if ((($2 == "(.*)" || $2 == "^(.*)" || $2 == "(.*)$" || $2 == "^(.*)$") &&
                         target == "public/$1") ||
                        (entry == "" && $2 == "^$" && target == "public/") ||
                        (entry == "index.htm" && $2 == "^index\\.htm$" && target == "public/index.htm"))
                        found = 1
                }
                END { exit !found }
            ' "$directory/.htaccess" 2>/dev/null; then
                public=true
            fi
        fi
        if [[ $CLI_JSON == 1 ]]; then
            printf '%s{"name":%s,"public":%s,"entry":%s}' "$separator" "$(jstr "$name")" "$public" "$(jstr "$entry")" >&3
            separator=,
        elif [[ $CLI_QUIET == 0 ]]; then
            printf '%s\n' "$name" >&3
        fi
        count=$((count + 1))
        [[ $count -lt 100 ]] || break
    done
    [[ $CLI_JSON == 1 ]] && printf ']}\n' >&3
    CLI_EXIT=0
}

cmd_cli_usage() {
    [[ $CLI_QUIET == 1 ]] && { CLI_EXIT=0; return; }
    cat >&3 <<'USAGE'
phpup — Power tools for local PHP development

Usage:
  phpup.sh                            interactive dashboard
  phpup.sh status [--fast] [--json]   report stack state
  phpup.sh start|stop|restart         control services (idempotent)
  phpup.sh service start|stop apache|php|mariadb
                                      control one service (pacman)
  phpup.sh dashboard [install|update|backup|website-root|delete|fu]
                                      open the dashboard or begin an action in a terminal
  phpup.sh apps [--json]               list projects under the active website root
  phpup.sh backup [--json]          write one portable dump of every database and user
  phpup.sh switch [--to <target>] [--path <dir>] [--dry-run] [--list] [--add] [--json]
                                      hand ports 80/3306 to a foreign stack (XAMPP) or back;
                                      --add --path <dir> registers one without switching
  phpup.sh website-root [--path <dir>] [--json]
                                      show or change the directory served by Apache
  phpup.sh version                    print version
  phpup.sh help                       this text

Flags:
  --json      payload on stdout (logs on stderr)
  --fast      status only: skip prerequisite checks (polling)
  --watch N   status only: repeat every N seconds as NDJSON
  --quiet     suppress human output

switch takes --to phpup (take the ports back) or an alias/path of a registered
foreign stack, --path <dir> to name its root, --list to show what is registered,
and --dry-run to print the plan without changing anything. It moves port
ownership only: it never migrates data and never edits the foreign stack.

Exit codes: 0 ok, 1 failed, 2 usage, 3 not installed, 4 elevation required, 5 port conflict
USAGE
    CLI_EXIT=0
}

cli_lifecycle_payload() {
    local action="$1" ok="$2" code="$3" changed="$4" message="$5" components="${6:-}"
    [[ -z "$components" ]] && components='{}'
    printf '{"schema":1,"ok":%s,"code":%s,"action":"%s","changed":%s,"components":%s,"warnings":[],"errors":[%s]}\n' \
        "$(jbool "$ok")" "$(jstr "$code")" "$action" "$(jbool "$changed")" "$components" "$(jstr "$message")" >&3
}

cmd_cli_lifecycle() {
    local action="$1"
    detect_all

    if [[ $STACK == 0 ]]; then
        [[ $CLI_JSON == 1 ]] && cli_lifecycle_payload "$action" 0 not_installed 0 "The web stack is not installed."
        [[ $CLI_JSON == 0 && $CLI_QUIET == 0 ]] && printf '%s: failed: not_installed\n' "$action" >&3
        CLI_EXIT=3
        return
    fi

    # JSON mode cannot answer a sudo password prompt, so require a cached
    # credential and let the caller relaunch elevated.
    if [[ $CLI_JSON == 1 && $EUID -ne 0 ]] && ! sudo -n true 2>/dev/null; then
        cli_lifecycle_payload "$action" 0 elevation_required 0 \
            "Controlling the stack needs root. Run once in a terminal, or grant NOPASSWD for the phpup commands."
        CLI_EXIT=4
        return
    fi

    local before_a before_m before_php=0 after_php=0 separate_php=0
    before_a=$(svc_running_flag apache)
    before_m=$(svc_running_flag mariadb)
    if ! php_via_apache; then
        separate_php=1
        before_php=$(svc_running_flag php)
    fi

    if [[ "$action" == "start" || "$action" == "restart" ]]; then
        local busy_port
        for busy_port in 80 3306; do
            if tcp_port_listening "$busy_port" && ! port_owner_active "$busy_port"; then
                cli_lifecycle_payload "$action" 0 port_conflict 0 \
                    "Port $busy_port is held by $(port_holder_label "$busy_port" 2>/dev/null)"
                CLI_EXIT=5
                return
            fi
        done
    fi

    case "$action" in
        start)   [[ $before_a == 1 && $before_m == 1 && $before_php == "$separate_php" ]] || start_services ;;
        stop)    [[ $before_a == 1 || $before_m == 1 || $before_php == 1 ]] && stop_services ;;
        restart) stop_services; sleep 1; start_services ;;
    esac

    local after_a after_m changed ok
    after_a=$(svc_running_flag apache)
    after_m=$(svc_running_flag mariadb)
    [[ $separate_php == 0 ]] || after_php=$(svc_running_flag php)
    changed=0
    [[ "$before_a" != "$after_a" || "$before_m" != "$after_m" || "$before_php" != "$after_php" ]] && changed=1
    ok=0
    if [[ "$action" == "stop" ]]; then
        [[ $after_a == 0 && $after_m == 0 && $after_php == 0 ]] && ok=1
    else
        [[ $after_a == 1 && $after_m == 1 && $after_php == "$separate_php" ]] && ok=1
    fi

    if [[ $CLI_JSON == 1 ]]; then
        local json comps
        json=$(build_cli_status_json)
        comps=$(printf '%s' "$json" | sed -n 's/.*"components":\({.*}\),"urls".*/\1/p')
        [[ -z "$comps" ]] && comps='{}'
        local code=""
        [[ $ok == 0 ]] && code="action_failed"
        cli_lifecycle_payload "$action" "$ok" "$code" "$changed" "" "$comps"
    elif [[ $CLI_QUIET == 0 ]]; then
        printf '%s: %s (changed: %s)\n' "$action" \
            "$([[ $ok == 1 ]] && echo ok || echo failed)" \
            "$([[ $changed == 1 ]] && echo true || echo false)" >&3
    fi
    [[ $ok == 1 ]] && CLI_EXIT=0 || CLI_EXIT=1
}

# ---- switch verb ----------------------------------------------------
switch_fail() {
    # switch_fail <exit-code> <slug> <message>
    SW_OK=0; SW_CODE="$2"; SW_ERR="$3"
    if [[ $CLI_JSON == 1 ]]; then
        emit_switch_payload
    else
        print_err "$3"
    fi
    CLI_EXIT="$1"
}

switch_registry_json() {
    local out="" line alias path kind
    while IFS=$'\t' read -r alias path kind _rest; do
        [[ -z "$alias" ]] && continue
        line="{\"alias\":$(jstr "$alias"),\"path\":$(jstr "$path"),\"kind\":$(jstr "$kind")}"
        out="${out:+$out,}$line"
    done <<< "$(foreign_registry_lines)"
    if [[ -n "$out" ]]; then printf '[%s]' "$out"; else printf 'null'; fi
}

switch_running_foreign_root() {
    # Prints the registered root whose binary holds 3306 or 80.
    local alias path kind port pid ppath
    while IFS=$'\t' read -r alias path kind _rest; do
        [[ -z "$path" ]] && continue
        for port in 3306 80; do
            pid=$(port_listener_pid "$port")
            [[ -z "$pid" ]] && continue
            ppath=$(process_path_for_pid "$pid")
            [[ -z "$ppath" ]] && continue
            case "$ppath" in
                "$path"/*) printf '%s' "$path"; return 0 ;;
            esac
        done
    done <<< "$(foreign_registry_lines)"
    return 1
}

switch_boot_state() {
    # What a hand-back should restore. Linux (apt/pacman) records is-enabled.
    # macOS has no start type that survives a stop (brew services unloads the
    # job), so a marker is all that is needed.
    local svc="$1"
    if [[ $USE_APT == 1 || ${USE_PACMAN:-0} == 1 ]]; then
        systemctl is-enabled "$svc" 2>/dev/null || true
    else
        printf 'brew'
    fi
}

switch_disable_phpup_boot() {
    [[ $USE_APT == 1 || ${USE_PACMAN:-0} == 1 ]] || return 0
    local apache_unit="apache2"
    [[ ${USE_PACMAN:-0} == 1 ]] && apache_unit="httpd"
    sudo systemctl disable "$apache_unit" >/dev/null 2>&1 || true
    sudo systemctl disable mariadb >/dev/null 2>&1 || true
    # A refused disable used to look identical to a successful one. Read it back:
    # a service still enabled comes up at boot and fights the foreign stack for
    # the same two ports.
    local still_enabled=()
    [[ "$(systemctl is-enabled "$apache_unit" 2>/dev/null)" == "enabled" ]] && still_enabled+=("$apache_unit")
    [[ "$(systemctl is-enabled mariadb 2>/dev/null)" == "enabled" ]] && still_enabled+=("mariadb")
    if [[ ${#still_enabled[@]} -gt 0 ]]; then
        SW_WARN="$SW_WARN
${still_enabled[*]} is still enabled at boot; it may start on the next reboot and take the ports back."
    fi
}

switch_restore_phpup_boot() {
    local sa="$1" sm="$2"
    [[ $USE_APT == 1 || ${USE_PACMAN:-0} == 1 ]] || return 0
    local apache_unit="apache2"
    [[ ${USE_PACMAN:-0} == 1 ]] && apache_unit="httpd"
    if [[ -n "$sa" && "$sa" != "disabled" ]]; then sudo systemctl enable "$apache_unit" >/dev/null 2>&1 || true; fi
    if [[ -n "$sm" && "$sm" != "disabled" ]]; then sudo systemctl enable mariadb >/dev/null 2>&1 || true; fi
}

switch_human_ports() {
    local port kind owner
    for port in 80 3306; do
        kind=$(port_owner_kind "$port" "$FOREIGN_ROOT")
        if [[ "$kind" == "free" ]]; then
            printf 'port %-5s %-8s free\n' "$port" "$kind" >&3
        else
            owner=$(port_holder_label "$port" 2>/dev/null || true)
            printf 'port %-5s %-8s %s\n' "$port" "$kind" "$owner" >&3
        fi
    done
}

switch_human_tail() {
    local line
    while IFS= read -r line; do [[ -n "$line" ]] && printf '  - %s\n' "$line" >&3; done <<< "${SW_STEPS:-}"
    [[ "${SW_CHANGED:-0}" == 1 ]] && printf 'Ports handed over.\n' >&3
    while IFS= read -r line; do [[ -n "$line" ]] && printf '  ! %s\n' "$line" >&3; done <<< "${SW_WARN:-}"
    [[ -n "${SW_ERR:-}" ]] && printf '  x %s\n' "$SW_ERR" >&3
    return 0
}

cmd_cli_switch_to_foreign() {
    local alias="$CLI_TO" path kind

    if [[ -n "$CLI_PATH" ]]; then
        if ! detect_foreign_stack "$CLI_PATH"; then
            switch_fail 2 usage "'$CLI_PATH' is not a stack phpup can switch to (expected xamppfiles/ or lampp)."
            return
        fi
        alias=$(foreign_alias_for "$FOREIGN_ROOT")
    else
        path=$(foreign_registry_field "$alias" 2)
        if [[ -z "$path" ]]; then
            switch_fail 2 usage "Unknown target '$alias'. Register it first: switch --to $alias --path /Applications/XAMPP"
            return
        fi
        if ! detect_foreign_stack "$path"; then
            switch_fail 2 usage "Registered stack '$alias' is gone from $path."
            return
        fi
    fi

    SW_TO="$alias"
    # `stack` is an array in every branch: the registry list already is one, and a
    # single resolved stack is wrapped so a client never meets two shapes.
    SW_STACK="[$(switch_stack_json "$alias")]"

    local kind80 kind3306 phpup_ports="" blocked=""
    kind80=$(port_owner_kind 80 "$FOREIGN_ROOT")
    kind3306=$(port_owner_kind 3306 "$FOREIGN_ROOT")
    SW_PORTS=$(switch_ports_json)
    [[ "$kind80" == "phpup" ]] && phpup_ports="$phpup_ports 80"
    [[ "$kind3306" == "phpup" ]] && phpup_ports="$phpup_ports 3306"
    [[ "$kind80" == "other" || "$kind80" == "unknown" ]] && blocked="$blocked 80"
    [[ "$kind3306" == "other" || "$kind3306" == "unknown" ]] && blocked="$blocked 3306"

    if [[ -n "$blocked" ]]; then
        switch_fail 5 port_conflict "Port(s)$blocked held by something phpup cannot attribute. Nothing was stopped."
        return
    fi
    # Nothing of OURS is holding the ports. If the foreign stack has them, there is
    # nothing to do; if they are simply free, fall through and start the foreign
    # stack — reporting "already held" there was a no-op that left both stacks down.
    if [[ -z "$phpup_ports" ]] && { [[ "$kind80" == "foreign" ]] || [[ "$kind3306" == "foreign" ]]; }; then
        SW_OK=1; SW_CHANGED=0; SW_STEPS="ports already held by $alias"
        if [[ $CLI_JSON == 1 ]]; then emit_switch_payload; else switch_human_ports; printf 'Ports are already held by %s.\n' "$alias" >&3; fi
        CLI_EXIT=0; return
    fi

    if [[ -n "$phpup_ports" ]]; then
        SW_STEPS="stop phpup apache and mariadb"
        if [[ $USE_APT == 1 ]]; then SW_STEPS="$SW_STEPS
disable apache2 and mariadb at boot"; fi
        if [[ ${USE_PACMAN:-0} == 1 ]]; then SW_STEPS="$SW_STEPS
disable httpd and mariadb at boot"; fi
        if [[ $OSTYPE == darwin* ]]; then SW_STEPS="$SW_STEPS
disable any launchd agent pointing at $FOREIGN_ROOT"; fi
        SW_STEPS="$SW_STEPS
start $alias apache and mariadb"
    else
        SW_STEPS="ports were free — start $alias apache and mariadb"
    fi
    SW_WARN="The foreign stack is not managed by phpup, so after a reboot nothing will be listening until it is started again."

    if [[ $CLI_DRY == 1 ]]; then
        SW_OK=1; SW_CHANGED=0
        if [[ $CLI_JSON == 1 ]]; then emit_switch_payload; else switch_human_ports; switch_human_tail; fi
        CLI_EXIT=0; return
    fi
    if ! switch_elevation_ok; then
        switch_fail 4 elevation_required "Handing the ports over needs root. Run once in a terminal, or grant NOPASSWD for the phpup commands."
        return
    fi

    # This write is what makes phpup recoverable: it records the start types the
    # handover is about to disable. If it fails, stop now — before phpup's own
    # stack is switched off — or the user is left with a dead stack after the
    # next reboot and nothing on disk explaining why.
    local _sw_apache_unit="apache2"
    [[ ${USE_PACMAN:-0} == 1 ]] && _sw_apache_unit="httpd"
    if ! foreign_registry_set "$alias" "$FOREIGN_ROOT" "$FOREIGN_KIND" "$(switch_boot_state "$_sw_apache_unit")" "$(switch_boot_state mariadb)"; then
        switch_fail 1 action_failed "Could not write the stack registry at $FOREIGN_REGISTRY, so phpup's start types could not be recorded. Nothing was changed."
        return
    fi
    if ! foreign_active_set "$FOREIGN_ROOT"; then
        SW_WARN="$SW_WARN
The holder record at $FOREIGN_ACTIVE could not be written; the panel will report this stack as unknown until it is switched back."
    fi
    # PATH is not part of the handover, by design: the switch moves ports and
    # boot state, never the shell environment, so `php -v` still answers with
    # phpup's build. Name the binaries instead.
    SW_WARN="$SW_WARN
PATH still resolves php and mysql to phpup; use $FOREIGN_ROOT/bin/php and $FOREIGN_ROOT/bin/mysql while $FOREIGN_ROOT holds the ports."
    stop_services
    switch_disable_phpup_boot

    if ! switch_wait_ports free 20 $phpup_ports; then
        switch_fail 5 port_conflict "Ports did not fall:$phpup_ports"
        return
    fi

    [[ $OSTYPE == darwin* ]] && foreign_launchd_disable
    start_foreign_stack
    if ! switch_wait_ports listening 30 80 3306; then
        SW_CHANGED=1
        switch_fail 1 action_failed "$alias did not start listening. Start it from its own control panel and check its logs."
        return
    fi

    kind80=$(port_owner_kind 80 "$FOREIGN_ROOT")
    kind3306=$(port_owner_kind 3306 "$FOREIGN_ROOT")
    SW_PORTS=$(switch_ports_json)
    if [[ "$kind80" == "phpup" || "$kind3306" == "phpup" ]]; then
        SW_CHANGED=1
        switch_fail 1 action_failed "A phpup process still holds one of the ports after the handover."
        return
    fi

    SW_OK=1; SW_CHANGED=1
    if [[ $CLI_JSON == 1 ]]; then emit_switch_payload; else switch_human_ports; switch_human_tail; fi
    CLI_EXIT=0
}

cmd_cli_switch_to_phpup() {
    local root="$CLI_PATH" alias path kind count=0

    if [[ -z "$root" ]]; then
        root=$(switch_running_foreign_root || true)
    fi
    if [[ -z "$root" ]]; then
        while IFS=$'\t' read -r alias path kind _rest; do
            [[ -z "$alias" ]] && continue
            count=$((count + 1)); root="$path"
        done <<< "$(foreign_registry_lines)"
        if [[ $count -gt 1 ]]; then
            switch_fail 2 usage "More than one foreign stack is registered. Name the one to stop with --path."
            return
        fi
    fi
    if [[ -z "$root" ]]; then
        switch_fail 2 usage "No foreign stack is holding the ports, and none is registered."
        return
    fi
    if ! detect_foreign_stack "$root"; then
        switch_fail 2 usage "'$root' is not a stack phpup can switch back from."
        return
    fi

    alias=$(foreign_alias_for "$FOREIGN_ROOT")
    # Remember the stack that just held the ports, so the next `switch --to <alias>`
    # needs no --path. Harmless when it is already registered.
    if ! foreign_registry_lines | awk -F'\t' -v p="$FOREIGN_ROOT" '$2 == p { f = 1 } END { exit !f }'; then
        foreign_registry_set "$alias" "$FOREIGN_ROOT" "$FOREIGN_KIND" "" ""
    fi
    SW_TO="phpup"
    SW_STACK="[$(switch_stack_json "$alias")]"

    local kind80 kind3306 foreign_ports="" blocked=""
    kind80=$(port_owner_kind 80 "$FOREIGN_ROOT")
    kind3306=$(port_owner_kind 3306 "$FOREIGN_ROOT")
    SW_PORTS=$(switch_ports_json)
    [[ "$kind80" == "foreign" ]] && foreign_ports="$foreign_ports 80"
    [[ "$kind3306" == "foreign" ]] && foreign_ports="$foreign_ports 3306"
    [[ "$kind80" == "other" || "$kind80" == "unknown" ]] && blocked="$blocked 80"
    [[ "$kind3306" == "other" || "$kind3306" == "unknown" ]] && blocked="$blocked 3306"

    if [[ -n "$blocked" ]]; then
        switch_fail 5 port_conflict "Port(s)$blocked held by something phpup cannot attribute. Nothing was stopped."
        return
    fi
    if [[ -z "$foreign_ports" ]]; then
        SW_OK=1; SW_CHANGED=0; SW_STEPS="ports already held by phpup"
        if [[ $CLI_JSON == 1 ]]; then emit_switch_payload; else switch_human_ports; printf 'Ports are already held by phpup.\n' >&3; fi
        CLI_EXIT=0; return
    fi

    SW_STEPS="stop $alias apache and mariadb
restore phpup boot state
start phpup apache and mariadb"

    if [[ $CLI_DRY == 1 ]]; then
        SW_OK=1; SW_CHANGED=0
        if [[ $CLI_JSON == 1 ]]; then emit_switch_payload; else switch_human_ports; switch_human_tail; fi
        CLI_EXIT=0; return
    fi
    if ! switch_elevation_ok; then
        switch_fail 4 elevation_required "Taking the ports back needs root. Run once in a terminal, or grant NOPASSWD for the phpup commands."
        return
    fi

    stop_foreign_stack
    if [[ -n "${FOREIGN_UNTOUCHABLE:-}" ]]; then
        switch_fail 5 port_conflict "Cannot identify ${FOREIGN_UNTOUCHABLE} by executable path. Close the stack from its own control panel, then try again."
        return
    fi
    if ! switch_wait_ports free 20 $foreign_ports; then
        switch_fail 5 port_conflict "Ports did not fall:$foreign_ports"
        return
    fi

    switch_restore_phpup_boot "$(foreign_registry_field "$alias" 4)" "$(foreign_registry_field "$alias" 5)"
    start_services
    if ! switch_wait_ports listening 30 80 3306; then
        SW_CHANGED=1
        switch_fail 1 action_failed "phpup did not come back on 80 and 3306. Run the dashboard to see which component failed."
        return
    fi

    kind80=$(port_owner_kind 80 "$FOREIGN_ROOT")
    kind3306=$(port_owner_kind 3306 "$FOREIGN_ROOT")
    SW_PORTS=$(switch_ports_json)
    if [[ "$kind80" == "foreign" || "$kind3306" == "foreign" ]]; then
        SW_CHANGED=1
        switch_fail 1 action_failed "$alias still holds one of the ports after switching back."
        return
    fi

    foreign_registry_clear_state "$alias"
    foreign_active_clear
    SW_OK=1; SW_CHANGED=1
    if [[ $CLI_JSON == 1 ]]; then emit_switch_payload; else switch_human_ports; switch_human_tail; fi
    CLI_EXIT=0
}

cmd_cli_switch() {
    detect_all
    SW_OK=0; SW_CODE=""; SW_TO="$CLI_TO"; SW_CHANGED=0; SW_DRY="$CLI_DRY"
    SW_STEPS=""; SW_WARN=""; SW_ERR=""; SW_STACK="null"; SW_PORTS="null"

    if [[ $CLI_LIST == 1 ]]; then
        SW_OK=1; SW_STACK=$(switch_registry_json); SW_PORTS=$(switch_ports_json)
        if [[ $CLI_JSON == 1 ]]; then
            emit_switch_payload
        else
            switch_human_ports
            if [[ "$SW_STACK" == "null" ]]; then printf 'No foreign stacks registered.\n' >&3; fi
            foreign_registry_lines | awk -F'\t' 'NF>=3 {printf "  %-18s %s\n", $1, $2}' >&3
        fi
        CLI_EXIT=0; return
    fi

    # --add: register a stack for later handovers without touching the ports. The
    # panel needs this: a user with several XAMPP roots wants them all listed
    # before switching to any of them.
    if [[ $CLI_ADD == 1 ]]; then
        if [[ -z "$CLI_PATH" ]]; then
            switch_fail 2 usage "Add needs --path <dir>"
            return
        fi
        if ! detect_foreign_stack "$CLI_PATH"; then
            switch_fail 2 usage "'$CLI_PATH' is not a stack phpup can switch to (expected xamppfiles/ or lampp)."
            return
        fi
        local add_alias
        add_alias=$(foreign_alias_for "$FOREIGN_ROOT")
        SW_TO="$add_alias"; SW_PORTS="null"
        if [[ $CLI_DRY == 1 ]]; then
            SW_OK=1; SW_CHANGED=0
            SW_STEPS="would register $add_alias at $FOREIGN_ROOT"
        else
            if ! foreign_registry_set "$add_alias" "$FOREIGN_ROOT" "$FOREIGN_KIND" "" ""; then
                switch_fail 1 action_failed "Could not write the stack registry at $FOREIGN_REGISTRY; nothing was registered."
                return
            fi
            SW_OK=1; SW_CHANGED=1
            SW_STEPS="registered $add_alias at $FOREIGN_ROOT"
        fi
        SW_STACK=$(switch_registry_json)
        if [[ $CLI_JSON == 1 ]]; then
            emit_switch_payload
        else
            printf 'Registered %s at %s\n' "$add_alias" "$FOREIGN_ROOT" >&3
        fi
        CLI_EXIT=0; return
    fi

    # --remove: drop a root from the registry. Refused while it holds the ports,
    # because that record is what gets phpup its stack back.
    if [[ $CLI_REMOVE == 1 ]]; then
        local want="$CLI_PATH"
        if [[ -z "$want" && -n "$CLI_TO" ]]; then
            local hits n
            hits=$(foreign_registry_lines | awk -F'\t' -v a="$CLI_TO" '$1==a {print $2}')
            n=$(printf '%s\n' "$hits" | grep -c . || true)
            if [[ "$n" -gt 1 ]]; then
                switch_fail 2 usage "'$CLI_TO' matches $n registered stacks: $(printf '%s' "$hits" | tr '\n' ',' | sed 's/,$//'). Pass --path to say which one."
                return
            fi
            if [[ "$n" -eq 0 ]]; then
                switch_fail 2 usage "No registered stack called '$CLI_TO'."
                return
            fi
            want="$hits"
        fi
        if [[ -z "$want" ]]; then
            switch_fail 2 usage "Remove needs --path <dir>"
            return
        fi
        local gone
        gone=$(foreign_registry_lines | awk -F'\t' -v p="${want%/}" '$2==p {print $1}' | head -1)
        if [[ -z "$gone" ]]; then
            switch_fail 2 usage "'$want' is not a registered stack."
            return
        fi
        if [[ -f "$FOREIGN_ACTIVE" ]] && [[ "$(foreign_active_path)" == "${want%/}" ]]; then
            switch_fail 5 active_stack "$want holds the ports right now; run switch --to phpup first, then remove it."
            return
        fi
        if [[ $CLI_DRY == 1 ]]; then
            SW_OK=1; SW_CHANGED=0
            SW_STEPS="would remove $gone at $want"
        else
            foreign_registry_remove "$want"
            SW_OK=1; SW_CHANGED=1
            SW_STEPS="removed $gone at $want"
        fi
        SW_TO=""; SW_PORTS="null"; SW_STACK=$(switch_registry_json)
        if [[ $CLI_JSON == 1 ]]; then
            emit_switch_payload
        else
            printf 'Removed %s at %s\n' "$gone" "$want" >&3
        fi
        CLI_EXIT=0; return
    fi

    if [[ -z "$CLI_TO" ]]; then
        FOREIGN_ROOT=$(switch_running_foreign_root || true)
        SW_OK=1; SW_STACK=$(switch_registry_json); SW_PORTS=$(switch_ports_json)
        if [[ $CLI_JSON == 1 ]]; then
            emit_switch_payload
        else
            switch_human_ports
            if [[ "$SW_STACK" == "null" ]]; then printf 'No foreign stacks registered.\n' >&3; fi
            foreign_registry_lines | awk -F'\t' 'NF>=3 {printf "  %-18s %s\n", $1, $2}' >&3
        fi
        CLI_EXIT=0; return
    fi

    if [[ "$CLI_TO" == "phpup" ]]; then
        if [[ $STACK == 0 ]]; then
            switch_fail 3 not_installed "The web stack is not installed."
            return
        fi
        cmd_cli_switch_to_phpup
    else
        cmd_cli_switch_to_foreign
    fi
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            status|start|stop|restart|switch|backup|restore|version|help)
                CLI_VERB="$1"; CLI_MODE=1 ;;
            website-root|apps)
                CLI_VERB="$1"; CLI_MODE=1 ;;
            --json|-Json|json) CLI_JSON=1 ;;
            --fast|-Fast|fast) CLI_FAST=1 ;;
            --quiet|-Quiet|quiet) CLI_QUIET=1 ;;
            --no-color|-NoColor) : ;;
            --watch|-Watch)
                shift
                CLI_WATCH="${1:-2}"
                [[ "$CLI_WATCH" =~ ^[0-9]+$ ]] || CLI_WATCH=2
                CLI_MODE=1; CLI_VERB="${CLI_VERB:-status}"; CLI_JSON=1 ;;
            --watch=*)
                CLI_WATCH="${1#*=}"
                [[ "$CLI_WATCH" =~ ^[0-9]+$ ]] || CLI_WATCH=2
                CLI_MODE=1; CLI_VERB="${CLI_VERB:-status}"; CLI_JSON=1 ;;
            --help|-Help) CLI_VERB=help; CLI_MODE=1 ;;
            --version) CLI_VERB=version; CLI_MODE=1 ;;
            --to|-To) shift; CLI_TO="${1:-}" ;;
            --add|-Add) CLI_ADD=1 ;;
            --remove|-Remove) CLI_REMOVE=1 ;;
            --to=*) CLI_TO="${1#*=}" ;;
            --path|-Path) shift; CLI_PATH_SET=1; CLI_PATH="${1:-}" ;;
            --path=*) CLI_PATH_SET=1; CLI_PATH="${1#*=}" ;;
            --dry-run|-DryRun) CLI_DRY=1 ;;
            --list|-List) CLI_LIST=1 ;;
            *)
                # `phpup restore 2` — the only verb that takes a bare positional.
                if [[ "$CLI_VERB" == "restore" && -z "${CLI_RESTORE_TARGET:-}" ]]; then
                    CLI_RESTORE_TARGET="$1"
                    shift
                    continue
                fi
                printf 'Unknown argument: %s\n' "$1" >&2
                CLI_MODE=1; CLI_VERB=""; CLI_EXIT=2 ;;
        esac
        shift
    done
}

run_cli() {
    case "$CLI_VERB" in
        status)  cmd_cli_status ;;
        version) cmd_cli_version ;;
        help)    cmd_cli_usage ;;
        start|stop|restart) cmd_cli_lifecycle "$CLI_VERB" ;;
        switch)  cmd_cli_switch ;;
        backup)  cmd_cli_backup ;;
        restore) cmd_cli_restore ;;
        website-root) cmd_cli_website_root ;;
        apps) cmd_cli_apps ;;
        *)
            [[ $CLI_EXIT == 2 ]] || printf 'Unknown command: %s\n' "$CLI_VERB" >&2
            [[ $CLI_QUIET == 0 ]] && printf "Run 'phpup.sh help' for usage.\n" >&2
            CLI_EXIT=2 ;;
    esac
}

init_stack_env() {
    # Shared by the dashboard and CLI paths. The Intel notice writes a marker
    # file, so it stays out of CLI mode (status must not write to disk).
    if [[ $USE_APT == 0 && ${USE_PACMAN:-0} == 0 ]]; then
        check_brew_path
        if brew --version &>/dev/null; then
            HOMEBREW=1
            BREW_PREFIX=$(brew --prefix)
        fi
    fi
    detect_backend
    if [[ $USE_PORTS == 1 ]]; then
        export PATH="${PORT_PREFIX}/bin:${PORT_PREFIX}/sbin:${PATH}"
    fi
    [[ $CLI_MODE == 0 ]] && intel_brew_notice
    migrate_config
    load_config
    refresh_website_root
    detect_all
}

main() {
    local initial_action="" command
    case "${1:-}" in
        service)
            shift
            CLI_MODE=1
            init_stack_env
            cmd_cli_service "$@"
            return $?
            ;;
        dashboard)
            initial_action="${2:-}"
            if [[ $# -gt 2 ]]; then
                print_err "Usage: phpup.sh dashboard [install|update|backup|website-root|delete|fu]"
                return 2
            fi
            case "$initial_action" in
                ""|install|update|backup|website-root|delete|fu) ;;
                *) print_err "Unknown dashboard action: $initial_action"; return 2 ;;
            esac
            ;;
        *) parse_args "$@" ;;
    esac

    if [[ $CLI_MODE == 1 ]]; then
        # fd3 = the real stdout, reserved for the payload. Everything else,
        # including every print_* helper, lands on stderr from here on.
        exec 3>&1 1>&2
        init_stack_env
        run_cli
        exit "$CLI_EXIT"
    fi

    # Reconnect stdin to terminal (needed when piped via curl | bash)
    exec < /dev/tty

    init_stack_env


    # Main loop
    while true; do
        # Re-detect each render so the dashboard reflects the live system
        # (external changes — e.g. a fu switch in another terminal — can't
        # leave the Web Stack row stale)
        detect_all
        refresh_website_root
        if [[ -n "$initial_action" ]]; then
            command="$initial_action"
            initial_action=""
        else
            show_dashboard
            printf "${BOLD}==> Enter command:${RESET} "
            read -r command || return 0
        fi

        printf "\n"

        case "${command}" in
            [iI]|[iI]nstall)
                cmd_install
                # Re-detect for dashboard refresh
                if [[ $USE_APT == 0 && ${USE_PACMAN:-0} == 0 ]]; then
                    check_brew_path
                    if brew --version &>/dev/null; then
                        HOMEBREW=1
                        BREW_PREFIX=$(brew --prefix)
                    fi
                fi
                # Re-check ports backend (a bootstrap may have added port)
                [[ $USE_PORTS == 1 ]] && { [[ -x /opt/local/bin/port ]] && MACPORTS=1; detect_backend; export PATH="/opt/local/bin:/opt/local/sbin:$PATH"; }
                detect_all
                ;;
            [uU]|[uU]pdate)
                cmd_update
                if [[ $USE_APT == 0 && ${USE_PACMAN:-0} == 0 ]]; then
                    check_brew_path
                    if brew --version &>/dev/null; then
                        HOMEBREW=1
                        BREW_PREFIX=$(brew --prefix)
                    fi
                fi
                # Re-check ports backend (a bootstrap may have added port)
                [[ $USE_PORTS == 1 ]] && { [[ -x /opt/local/bin/port ]] && MACPORTS=1; detect_backend; export PATH="/opt/local/bin:/opt/local/sbin:$PATH"; }
                detect_all
                ;;
            [rR]|[rR]estart)
                if [[ $STACK == 0 ]]; then
                    print_err "Nothing to restart — stack is not installed."
                    printf "\n"
                    read -r -p "Press Enter to continue..."
                else
                    restart_services
                    print_ok "Waiting for services to stabilise..."
                    sleep 3
                fi
                ;;
            [sS]|[sS]tart|[sS]top)
                if [[ $STACK == 0 ]]; then
                    print_err "Nothing to start/stop — stack is not installed."
                    printf "\n"
                    read -r -p "Press Enter to continue..."
                else
                    toggle_services
                    detect_all
                    printf "\n"
                    read -r -p "Press Enter to continue..."
                fi
                ;;
            [bB]|[bB]ackup)
                cmd_backup
                detect_all
                ;;
            [wW]|[wW]ebsite-root)
                cmd_dashboard_website_root
                ;;
            [dD]|[dD]elete)
                cmd_delete
                ;;
            fu|FU|fU|Fu)
                cmd_forced_update
                ;;
            [qQ]|[qQ]uit)
                printf "[${GREEN}  OK  ${RESET}] Goodbye!\n\n"
                return 0
                ;;
            *)
                print_err "Command not recognized."
                printf "\n"
                read -r -p "Press Enter to continue..."
                ;;
        esac
    done
}

# ---- Run ----------------------------------------------------
main "$@"
