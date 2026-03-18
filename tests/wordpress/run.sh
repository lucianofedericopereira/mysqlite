#!/usr/bin/env bash
# Unattended WordPress + mysqlite integration test.
# Downloads WordPress, configures it against mysqlite, installs via wp-cli,
# and serves with PHP's built-in server.
#
# Usage:
#   ./run.sh          Start everything (build + download + install + serve)
#   ./run.sh stop     Kill background processes started by this script
#   ./run.sh clean    Remove downloaded files and SQLite database

set -euo pipefail

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
WP_DIR="$SCRIPT_DIR/wp"
RUN_DIR="$SCRIPT_DIR/run"          # PIDs and runtime files

MYSQLITE_PORT="${MYSQLITE_PORT:-3306}"
WP_HTTP_PORT="${WP_HTTP_PORT:-8080}"
DB_NAME="wordpress"
DB_USER="root"
DB_PASS=""
ADMIN_USER="admin"
ADMIN_PASS="mysqlite"
ADMIN_EMAIL="admin@mysqlite.local"
SITE_TITLE="WordPress on mysqlite"
SITE_URL="http://localhost:$WP_HTTP_PORT"

MYSQLITE_BIN="$PROJECT_ROOT/mysqlite"
MYSQLITE_CFG="$RUN_DIR/mysqlite.ini"
MYSQLITE_DB="$RUN_DIR/wordpress.sqlite"
MYSQLITE_PID="$RUN_DIR/mysqlite.pid"
PHP_PID="$RUN_DIR/php.pid"
WP_CLI="$RUN_DIR/wp-cli.phar"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
log()  { echo -e "${GREEN}[+]${NC} $*"; }
info() { echo -e "${CYAN}[·]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
die()  { echo -e "${RED}[✗]${NC} $*" >&2; exit 1; }

pid_alive() { [ -f "$1" ] && kill -0 "$(cat "$1")" 2>/dev/null; }

# ---------------------------------------------------------------------------
# stop / clean subcommands
# ---------------------------------------------------------------------------
if [ "${1:-}" = "stop" ]; then
    for pidfile in "$PHP_PID" "$MYSQLITE_PID"; do
        if pid_alive "$pidfile"; then
            kill "$(cat "$pidfile")" 2>/dev/null && log "Stopped $(basename "$pidfile" .pid)"
        fi
        rm -f "$pidfile"
    done
    exit 0
fi

if [ "${1:-}" = "clean" ]; then
    bash "$0" stop 2>/dev/null || true
    rm -rf "$WP_DIR" "$RUN_DIR"
    log "Cleaned."
    exit 0
fi

# ---------------------------------------------------------------------------
# Prerequisites
# ---------------------------------------------------------------------------
for cmd in php curl tar; do
    command -v "$cmd" &>/dev/null || die "Required tool not found: $cmd"
done

php_ver=$(php -r 'echo PHP_MAJOR_VERSION;')
[ "$php_ver" -ge 7 ] || die "PHP 7+ required (found: $(php --version | head -1))"

mkdir -p "$RUN_DIR"

# ---------------------------------------------------------------------------
# 1. Build mysqlite
# ---------------------------------------------------------------------------
if [ ! -x "$MYSQLITE_BIN" ]; then
    log "Building mysqlite..."
    cd "$PROJECT_ROOT"
    nimble build -y 2>&1 | grep -v "^$" | tail -10
    [ -x "$MYSQLITE_BIN" ] || die "Build failed — binary not found at $MYSQLITE_BIN"
else
    info "mysqlite binary already built."
fi

# ---------------------------------------------------------------------------
# 2. Write mysqlite config
# ---------------------------------------------------------------------------
cat > "$MYSQLITE_CFG" <<EOF
[server]
host = 127.0.0.1
port = $MYSQLITE_PORT

[database]
path = $MYSQLITE_DB

[auth]
user = root
password =
EOF

# ---------------------------------------------------------------------------
# 3. Start mysqlite (background)
# ---------------------------------------------------------------------------
if pid_alive "$MYSQLITE_PID"; then
    warn "mysqlite already running (pid $(cat "$MYSQLITE_PID"))."
else
    log "Starting mysqlite on port $MYSQLITE_PORT..."
    "$MYSQLITE_BIN" --config "$MYSQLITE_CFG" \
        > "$RUN_DIR/mysqlite.log" 2>&1 &
    echo $! > "$MYSQLITE_PID"
    # Wait until port is open (max 10s)
    for i in $(seq 1 20); do
        if php -r "
            \$s = @fsockopen('127.0.0.1', $MYSQLITE_PORT, \$e, \$m, 0.5);
            if (\$s) { fclose(\$s); exit(0); } exit(1);
        " 2>/dev/null; then
            break
        fi
        sleep 0.5
        if [ "$i" -eq 20 ]; then
            cat "$RUN_DIR/mysqlite.log"
            die "mysqlite did not start within 10s"
        fi
    done
    log "mysqlite ready."
fi

# ---------------------------------------------------------------------------
# 4. Download WordPress
# ---------------------------------------------------------------------------
if [ ! -f "$WP_DIR/wp-login.php" ]; then
    log "Downloading WordPress (latest)..."
    mkdir -p "$WP_DIR"
    curl -fsSL https://wordpress.org/latest.tar.gz \
        | tar -xz --strip-components=1 -C "$WP_DIR"
    log "WordPress downloaded."
else
    info "WordPress already present."
fi

# ---------------------------------------------------------------------------
# 5. Download wp-cli
# ---------------------------------------------------------------------------
if [ ! -x "$WP_CLI" ]; then
    log "Downloading wp-cli..."
    curl -fsSL \
        https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar \
        -o "$WP_CLI"
    chmod +x "$WP_CLI"
fi

WP="php $WP_CLI --path=$WP_DIR --allow-root"

# ---------------------------------------------------------------------------
# 6. Create wp-config.php
# ---------------------------------------------------------------------------
if [ ! -f "$WP_DIR/wp-config.php" ]; then
    log "Creating wp-config.php..."
    $WP config create \
        --dbname="$DB_NAME" \
        --dbuser="$DB_USER" \
        --dbpass="$DB_PASS" \
        --dbhost="127.0.0.1:$MYSQLITE_PORT" \
        --skip-check \
        --force
    # Disable fsockopen / cron pings that would fail in dev
    $WP config set WP_DEBUG true --raw
    $WP config set WP_DEBUG_LOG true --raw
    $WP config set DISABLE_WP_CRON true --raw
    log "wp-config.php created."
fi

# ---------------------------------------------------------------------------
# 7. Install WordPress (unattended)
# ---------------------------------------------------------------------------
if ! $WP core is-installed 2>/dev/null; then
    log "Installing WordPress..."
    $WP core install \
        --url="$SITE_URL" \
        --title="$SITE_TITLE" \
        --admin_user="$ADMIN_USER" \
        --admin_password="$ADMIN_PASS" \
        --admin_email="$ADMIN_EMAIL" \
        --skip-email
    log "WordPress installed."
else
    info "WordPress already installed."
fi

# ---------------------------------------------------------------------------
# 8. Start PHP built-in server
# ---------------------------------------------------------------------------

# WordPress needs a router so pretty permalinks and wp-admin work with php -S
ROUTER="$RUN_DIR/router.php"
cat > "$ROUTER" <<'PHPEOF'
<?php
// Router for PHP built-in server: pass static files directly, else WordPress.
$uri = urldecode(parse_url($_SERVER['REQUEST_URI'], PHP_URL_PATH));
$wpRoot = __DIR__ . '/../wp';
$file = $wpRoot . $uri;
if ($uri !== '/' && file_exists($file) && !is_dir($file)) {
    return false; // serve static file as-is
}
// If URI maps to a real WP directory (e.g. /wp-admin/), serve its index.php
if (is_dir($file)) {
    $dirIndex = rtrim($file, '/') . '/index.php';
    if (file_exists($dirIndex)) {
        $_SERVER['SCRIPT_FILENAME'] = $dirIndex;
        chdir(dirname($dirIndex));
        include $dirIndex;
        return;
    }
}
// Pretty-permalink fallback: everything else → WordPress front-controller
$_SERVER['SCRIPT_FILENAME'] = $wpRoot . '/index.php';
include $wpRoot . '/index.php';
PHPEOF

if pid_alive "$PHP_PID"; then
    warn "PHP server already running (pid $(cat "$PHP_PID"))."
else
    log "Starting PHP built-in server on $SITE_URL ..."
    php -d mysqlnd.net_cmd_buffer_size=16777216 \
        -S "0.0.0.0:$WP_HTTP_PORT" -t "$WP_DIR" "$ROUTER" \
        > "$RUN_DIR/php.log" 2>&1 &
    echo $! > "$PHP_PID"
    sleep 1
    pid_alive "$PHP_PID" || { cat "$RUN_DIR/php.log"; die "PHP server failed to start."; }
fi

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------
echo ""
echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "${GREEN}  WordPress is running!${NC}"
echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "  Site:        ${CYAN}$SITE_URL${NC}"
echo -e "  Admin:       ${CYAN}$SITE_URL/wp-admin/${NC}"
echo -e "  User:        ${CYAN}$ADMIN_USER${NC}"
echo -e "  Password:    ${CYAN}$ADMIN_PASS${NC}"
echo -e "  Database:    ${CYAN}$MYSQLITE_DB${NC}"
echo -e "  mysqlite log:${CYAN} $RUN_DIR/mysqlite.log${NC}"
echo -e "  PHP log:     ${CYAN} $RUN_DIR/php.log${NC}"
echo ""
echo -e "  Stop:  ${YELLOW}./run.sh stop${NC}"
echo -e "  Clean: ${YELLOW}./run.sh clean${NC}"
echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"

# Tail logs so you can watch what's happening (Ctrl+C to stop watching,
# processes keep running in background)
echo ""
log "Tailing logs (Ctrl+C to detach — server keeps running):"
tail -f "$RUN_DIR/mysqlite.log" "$RUN_DIR/php.log"
