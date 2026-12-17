#!/usr/bin/env bash
# Exercise document-root changes against a fixture without touching the host stack.
set -e
cd "$(dirname "$0")/.."
# bash 3.2 (macOS) reads nothing from `source <(...)`: use a real file.
_lib=$(mktemp)
sed '$d' phpup.sh > "$_lib"
source "$_lib"
rm -f "$_lib"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
BASE_DIR="$tmp/phpup"
CONFIG_FILE="$BASE_DIR/config.json"
DEFAULT_DOC_ROOT="$BASE_DIR/www"
BREW_PREFIX="$tmp/brew"
USE_APT=0
USE_PACMAN=0
USE_PORTS=0
custom="$tmp/My Site & More/public"
mkdir -p "$DEFAULT_DOC_ROOT" "$custom" "$BREW_PREFIX/etc/httpd"
touch "$CONFIG_FILE"
conf="$BREW_PREFIX/etc/httpd/httpd.conf"
cat > "$conf" <<EOF
DocumentRoot $DEFAULT_DOC_ROOT
<Directory "$DEFAULT_DOC_ROOT/">
    AllowOverride None
    Require all granted
</Directory>
Alias /phpmyadmin "$tmp/pma"
<Directory "$tmp/pma">
    AllowOverride None
    Require local
</Directory>
EOF
cp "$conf" "$tmp/original"

sudo() {
    if [[ $1 == -n ]]; then shift; fi
    "$@"
}
is_service_running() { [[ $running == 1 ]]; }
apachectl() {
    printf '%s\n' "$1" >> "$tmp/calls"
    case "$1" in
        configtest) [[ $syntax_ok == 1 ]] ;;
        graceful) [[ $(website_root_config "$conf") != "$rejected_root" ]] ;;
        *) return 1 ;;
    esac
}

running=1
syntax_ok=1
rejected_root=""
refresh_website_root
[[ "$DOC_ROOT" == "$DEFAULT_DOC_ROOT" ]]
APACHE_ROOT_CTL=apachectl
apply_website_root "$DEFAULT_DOC_ROOT"
grep -q '^    AllowOverride All$' "$conf"
diff -u <(tail -5 "$tmp/original") <(tail -5 "$conf")
: > "$tmp/calls"
apply_website_root "$DEFAULT_DOC_ROOT"
[[ ! -s "$tmp/calls" ]]
apply_website_root "$custom"
grep -Fx "DocumentRoot \"$custom\"" "$conf"
grep -Fx "<Directory \"$custom\">" "$conf"
diff -u <(tail -5 "$tmp/original") <(tail -5 "$conf")
[[ $(cat "$tmp/calls") == $'configtest\ngraceful' ]]
refresh_website_root
[[ "$DOC_ROOT" == "$custom" ]]
APACHE_ROOT_CTL=apachectl
cp "$conf" "$tmp/custom"

syntax_ok=0
if apply_website_root "$DEFAULT_DOC_ROOT"; then exit 1; fi
cmp "$conf" "$tmp/custom"
syntax_ok=1

rejected_root="$DEFAULT_DOC_ROOT"
if apply_website_root "$DEFAULT_DOC_ROOT"; then exit 1; fi
cmp "$conf" "$tmp/custom"

running=0
: > "$tmp/calls"
apply_website_root "$DEFAULT_DOC_ROOT"
[[ $(cat "$tmp/calls") == configtest ]]
refresh_website_root
[[ "$DOC_ROOT" == "$DEFAULT_DOC_ROOT" ]]

# A package can restore the stock Apache config while phpup's config remains.
stock="$BREW_PREFIX/var/www"
mkdir -p "$stock"
cat > "$conf" <<EOF
DocumentRoot "$stock"
<Directory "$stock">
    AllowOverride None
</Directory>
EOF
refresh_website_root
[[ "$DOC_ROOT" == "$DEFAULT_DOC_ROOT" ]]
APACHE_ROOT_CTL=apachectl
apply_website_root "$stock"
refresh_website_root
[[ "$DOC_ROOT" == "$stock" ]]

exec 3>&1
parse_args website-root --path=
CLI_JSON=1
cmd_cli_website_root 3>"$tmp/result"
[[ $CLI_EXIT == 2 ]]
grep -q '"code":"invalid_path"' "$tmp/result"

DOC_ROOT="$tmp/apps"
mkdir -p "$DOC_ROOT"/{empty,.hidden,"Plain site","Public site/public","Rewrite site/public","Legacy HTML","Public HTML/public"}
mkdir -p "$DOC_ROOT/Rewrite HTM/public"
mkdir -p "$DOC_ROOT/Assets rewrite/public" "$DOC_ROOT/Root rewrite/public"
touch "$DOC_ROOT/.hidden/index.php" "$DOC_ROOT/Plain site/index.html" \
    "$DOC_ROOT/Public site/public/index.php" "$DOC_ROOT/Rewrite site/public/index.php"
touch "$DOC_ROOT/Legacy HTML/index.htm" "$DOC_ROOT/Public HTML/public/index.htm"
touch "$DOC_ROOT/Rewrite HTM/public/index.htm"
touch "$DOC_ROOT/Assets rewrite/public/index.php" "$DOC_ROOT/Root rewrite/public/index.html"
printf 'RewriteRule ^assets/(.*)$ public/assets/$1 [L]\n' > "$DOC_ROOT/Assets rewrite/.htaccess"
printf 'RewriteRule ^$ public/ [L]\n' > "$DOC_ROOT/Root rewrite/.htaccess"
printf 'RewriteRule (.*) public/$1 [L]\n' > "$DOC_ROOT/Rewrite HTM/.htaccess"
printf 'RewriteRule ^(.*)$ public/$1 [L]\n' > "$DOC_ROOT/Rewrite site/.htaccess"
cmd_cli_apps 3>"$tmp/result"
grep -qF '{"name":"Plain site","public":false,"entry":null}' "$tmp/result"
grep -qF '{"name":"Public site","public":true,"entry":null}' "$tmp/result"
grep -qF '{"name":"Rewrite site","public":false,"entry":null}' "$tmp/result"
grep -qF '{"name":"Legacy HTML","public":false,"entry":"index.htm"}' "$tmp/result"
grep -qF '{"name":"Public HTML","public":true,"entry":"index.htm"}' "$tmp/result"
grep -qF '{"name":"Rewrite HTM","public":false,"entry":"index.htm"}' "$tmp/result"
grep -qF '{"name":"Assets rewrite","public":true,"entry":null}' "$tmp/result"
grep -qF '{"name":"Root rewrite","public":false,"entry":null}' "$tmp/result"
if grep -qE 'empty|\.hidden' "$tmp/result"; then exit 1; fi
printf 'Website root checks passed\n'
