#!/usr/bin/env bash
# End-to-end SQL compatibility tests against a running mysqlite instance.
# Starts mysqlite on a temp port, runs SQL via PHP's mysqli, then stops it.
#
# Usage:
#   ./tests/test_compat.sh           Run all tests
#   ./tests/test_compat.sh --keep    Keep mysqlite running after tests
#
# Requires: php (with mysqli), the mysqlite binary already built

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MYSQLITE_BIN="$PROJECT_ROOT/mysqlite"
PORT=13307
TMP="$(mktemp -d)"
DB="$TMP/test.sqlite"
CFG="$TMP/mysqlite.ini"
PID_FILE="$TMP/mysqlite.pid"
KEEP="${1:-}"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
PASS=0; FAIL=0

pass() { echo -e "  ${GREEN}✓${NC} $1"; ((PASS++)); }
fail() { echo -e "  ${RED}✗${NC} $1"; ((FAIL++)); }
section() { echo -e "\n${YELLOW}▶ $1${NC}"; }

cleanup() {
    if [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
        kill "$(cat "$PID_FILE")" 2>/dev/null
    fi
    rm -rf "$TMP"
}
[ "$KEEP" != "--keep" ] && trap cleanup EXIT

# ---------------------------------------------------------------------------
# Start mysqlite
# ---------------------------------------------------------------------------
[ -x "$MYSQLITE_BIN" ] || { echo "Build mysqlite first: nimble build"; exit 1; }

cat > "$CFG" <<EOF
[server]
host = 127.0.0.1
port = $PORT

[database]
path = $DB

[auth]
user = root
password =
EOF

"$MYSQLITE_BIN" --config "$CFG" > "$TMP/mysqlite.log" 2>&1 &
echo $! > "$PID_FILE"

# Wait for port
for i in $(seq 1 20); do
    if php -r "\$s=@fsockopen('127.0.0.1',$PORT,\$e,\$m,0.5);if(\$s){fclose(\$s);exit(0);}exit(1);" 2>/dev/null; then
        break
    fi
    sleep 0.3
    [ "$i" -eq 20 ] && { cat "$TMP/mysqlite.log"; echo "mysqlite failed to start"; exit 1; }
done

# ---------------------------------------------------------------------------
# PHP helper: run SQL and return result as JSON
# ---------------------------------------------------------------------------
run_sql() {
    local sql="$1"
    php -r "
        \$m = new mysqli('127.0.0.1', 'root', '', 'test', $PORT);
        if (\$m->connect_error) { echo 'CONNECT_ERROR:' . \$m->connect_error; exit(1); }
        \$r = \$m->query(\"$sql\");
        if (\$r === false) { echo 'SQL_ERROR:' . \$m->error; exit(1); }
        if (\$r === true) { echo 'OK:' . \$m->affected_rows; exit(0); }
        \$rows = [];
        while (\$row = \$r->fetch_row()) \$rows[] = implode('|', array_map('strval', \$row));
        echo implode('\n', \$rows);
    " 2>/dev/null
}

run_sql_db() {
    local db="$1" sql="$2"
    php -r "
        \$m = new mysqli('127.0.0.1', 'root', '', '$db', $PORT);
        if (\$m->connect_error) { echo 'CONNECT_ERROR:' . \$m->connect_error; exit(1); }
        \$r = \$m->query(\"$sql\");
        if (\$r === false) { echo 'SQL_ERROR:' . \$m->error; exit(1); }
        if (\$r === true) { echo 'OK:' . \$m->affected_rows; exit(0); }
        \$rows = [];
        while (\$row = \$r->fetch_row()) \$rows[] = implode('|', array_map('strval', \$row));
        echo implode('\n', \$rows);
    " 2>/dev/null
}

assert_ok()    { local r; r=$(run_sql "$1"); [[ "$r" == OK:* ]] && pass "$2" || fail "$2 (got: $r)"; }
assert_eq()    { local r; r=$(run_sql "$1"); [ "$r" = "$3" ] && pass "$2" || fail "$2 (expected: $3, got: $r)"; }
assert_contains() { local r; r=$(run_sql "$1"); [[ "$r" == *"$3"* ]] && pass "$2" || fail "$2 (expected to contain: $3, got: $r)"; }
assert_error() { local r; r=$(run_sql "$1"); [[ "$r" == SQL_ERROR:* ]] && pass "$2" || fail "$2 (expected error, got: $r)"; }

# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------
run_sql "CREATE DATABASE IF NOT EXISTS test" > /dev/null 2>&1 || true

# ---------------------------------------------------------------------------
section "DDL — CREATE TABLE"
# ---------------------------------------------------------------------------
assert_ok "DROP TABLE IF EXISTS t1" "DROP TABLE IF EXISTS"
assert_ok "CREATE TABLE t1 (
    id INT NOT NULL AUTO_INCREMENT,
    name VARCHAR(255) NOT NULL,
    score DECIMAL(10,2) DEFAULT 0.0,
    active TINYINT(1) DEFAULT 1,
    created DATETIME,
    PRIMARY KEY (id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4" "CREATE TABLE with MySQL options"

assert_ok "CREATE TABLE t2 (
    id INT PRIMARY KEY AUTO_INCREMENT,
    t1_id INT NOT NULL,
    val TEXT,
    FOREIGN KEY (t1_id) REFERENCES t1(id) ON DELETE CASCADE
)" "CREATE TABLE with FOREIGN KEY"

assert_ok "CREATE TABLE t3 (
    id INT PRIMARY KEY,
    status ENUM('active','inactive','pending') DEFAULT 'active'
)" "CREATE TABLE with ENUM column"

# ---------------------------------------------------------------------------
section "DML — INSERT / SELECT"
# ---------------------------------------------------------------------------
assert_ok "INSERT INTO t1 (name, score, active) VALUES ('Alice', 9.5, 1)" "INSERT basic"
assert_ok "INSERT INTO t1 (name, score, active) VALUES ('Bob', 7.0, 0)" "INSERT second row"
assert_eq "SELECT COUNT(*) FROM t1" "row count" "2"
assert_eq "SELECT name FROM t1 WHERE id=1" "SELECT by id" "Alice"

# ---------------------------------------------------------------------------
section "INSERT IGNORE / ON DUPLICATE KEY UPDATE"
# ---------------------------------------------------------------------------
assert_ok "CREATE TABLE uniq (id INT PRIMARY KEY, val TEXT)" "CREATE unique table"
assert_ok "INSERT INTO uniq VALUES (1, 'first')" "INSERT first"
assert_ok "INSERT IGNORE INTO uniq VALUES (1, 'dupe')" "INSERT IGNORE duplicate"
assert_eq "SELECT val FROM uniq WHERE id=1" "INSERT IGNORE didn't overwrite" "first"

assert_ok "INSERT INTO uniq VALUES (2, 'original')" "INSERT for ON DUPLICATE"
assert_ok "INSERT INTO uniq (id, val) VALUES (2, 'updated') ON DUPLICATE KEY UPDATE val=VALUES(val)" "ON DUPLICATE KEY UPDATE"
assert_eq "SELECT val FROM uniq WHERE id=2" "ON DUPLICATE KEY UPDATE applied" "updated"

# ---------------------------------------------------------------------------
section "UPDATE / DELETE"
# ---------------------------------------------------------------------------
assert_ok "UPDATE t1 SET score=10.0 WHERE name='Alice'" "UPDATE"
assert_eq "SELECT score FROM t1 WHERE name='Alice'" "UPDATE applied" "10.0"
assert_ok "DELETE FROM t1 WHERE active=0" "DELETE"
assert_eq "SELECT COUNT(*) FROM t1" "DELETE applied" "1"

# ---------------------------------------------------------------------------
section "String escaping"
# ---------------------------------------------------------------------------
assert_ok "INSERT INTO t1 (name) VALUES ('O\\'Brien')" "INSERT with backslash-quote escape"
assert_eq "SELECT name FROM t1 WHERE name LIKE 'O%'" "Escaped quote stored correctly" "O'Brien"

# ---------------------------------------------------------------------------
section "MySQL functions"
# ---------------------------------------------------------------------------
assert_contains "SELECT NOW()" "NOW() returns datetime" "-"
assert_contains "SELECT CURDATE()" "CURDATE() returns date" "-"
assert_contains "SELECT DATE_FORMAT(NOW(), '%Y')" "DATE_FORMAT works" "20"

assert_eq "SELECT IF(1>0, 'yes', 'no')" "IF() true branch" "yes"
assert_eq "SELECT IF(1<0, 'yes', 'no')" "IF() false branch" "no"

assert_eq "SELECT IFNULL(NULL, 'fallback')" "IFNULL with NULL" "fallback"
assert_eq "SELECT IFNULL('val', 'fallback')" "IFNULL with value" "val"

assert_eq "SELECT COALESCE(NULL, NULL, 'third')" "COALESCE" "third"

assert_eq "SELECT SUBSTRING_INDEX('a.b.c', '.', 2)" "SUBSTRING_INDEX" "a.b"
assert_eq "SELECT FIND_IN_SET('b', 'a,b,c')" "FIND_IN_SET" "2"

assert_eq "SELECT LPAD('5', 3, '0')" "LPAD" "005"
assert_eq "SELECT RPAD('5', 3, '0')" "RPAD" "500"

assert_contains "SELECT MD5('hello')" "MD5" "5d41402abc4b2a76b9719d911017c592"

# ---------------------------------------------------------------------------
section "Date arithmetic"
# ---------------------------------------------------------------------------
assert_eq "SELECT DATE_ADD('2024-01-01', INTERVAL 7 DAY)" \
    "DATE_ADD 7 days" "2024-01-08"
assert_eq "SELECT DATE_SUB('2024-03-01', INTERVAL 1 MONTH)" \
    "DATE_SUB 1 month" "2024-02-01"

# ---------------------------------------------------------------------------
section "LIKE"
# ---------------------------------------------------------------------------
assert_ok "CREATE TABLE likes_test (s TEXT)" "create likes_test"
assert_ok "INSERT INTO likes_test VALUES ('_foo'), ('%bar'), ('baz')" "insert LIKE test data"
assert_eq "SELECT COUNT(*) FROM likes_test WHERE s LIKE '\\_foo'" \
    "LIKE with escaped underscore" "1"
assert_eq "SELECT COUNT(*) FROM likes_test WHERE s LIKE '\\%bar'" \
    "LIKE with escaped percent" "1"

# ---------------------------------------------------------------------------
section "GROUP_CONCAT"
# ---------------------------------------------------------------------------
assert_ok "CREATE TABLE gc_test (g INT, v TEXT)" "create group_concat table"
assert_ok "INSERT INTO gc_test VALUES (1,'a'),(1,'b'),(1,'c')" "insert group_concat data"
assert_contains "SELECT GROUP_CONCAT(v) FROM gc_test GROUP BY g" \
    "GROUP_CONCAT" "a"

# ---------------------------------------------------------------------------
section "SHOW commands"
# ---------------------------------------------------------------------------
assert_contains "SHOW TABLES" "SHOW TABLES lists created tables" "t1"
assert_contains "SHOW DATABASES" "SHOW DATABASES" "test"
assert_contains "SHOW VARIABLES" "SHOW VARIABLES" "version"
assert_contains "SHOW COLUMNS FROM t1" "SHOW COLUMNS" "name"
assert_contains "SHOW CREATE TABLE t1" "SHOW CREATE TABLE" "CREATE TABLE"
assert_contains "SHOW TABLE STATUS" "SHOW TABLE STATUS" "t1"

# ---------------------------------------------------------------------------
section "Transactions"
# ---------------------------------------------------------------------------
assert_ok "START TRANSACTION" "START TRANSACTION"
assert_ok "INSERT INTO t1 (name) VALUES ('TxTest')" "INSERT inside transaction"
assert_ok "ROLLBACK" "ROLLBACK"
assert_eq "SELECT COUNT(*) FROM t1 WHERE name='TxTest'" "ROLLBACK worked" "0"

assert_ok "BEGIN" "BEGIN"
assert_ok "INSERT INTO t1 (name) VALUES ('CommitTest')" "INSERT inside BEGIN"
assert_ok "COMMIT" "COMMIT"
assert_eq "SELECT COUNT(*) FROM t1 WHERE name='CommitTest'" "COMMIT persisted" "1"

# ---------------------------------------------------------------------------
section "Prepared statements (text protocol)"
# ---------------------------------------------------------------------------
assert_ok "PREPARE stmt1 FROM 'SELECT name FROM t1 WHERE id = ?'" "PREPARE"
assert_ok "SET @id = 1" "SET @var"
assert_ok "EXECUTE stmt1 USING @id" "EXECUTE prepared"
assert_ok "DEALLOCATE PREPARE stmt1" "DEALLOCATE"

# ---------------------------------------------------------------------------
section "DDL — ALTER TABLE"
# ---------------------------------------------------------------------------
assert_ok "ALTER TABLE t1 ADD COLUMN notes TEXT" "ALTER TABLE ADD COLUMN"
assert_contains "SHOW COLUMNS FROM t1" "new column appears in SHOW COLUMNS" "notes"
assert_ok "ALTER TABLE t1 ADD INDEX idx_name (name)" "ALTER TABLE ADD INDEX"

# ---------------------------------------------------------------------------
section "TRUNCATE"
# ---------------------------------------------------------------------------
assert_ok "CREATE TABLE trunc_test (id INT)" "create trunc table"
assert_ok "INSERT INTO trunc_test VALUES (1),(2),(3)" "insert trunc data"
assert_ok "TRUNCATE TABLE trunc_test" "TRUNCATE TABLE"
assert_eq "SELECT COUNT(*) FROM trunc_test" "TRUNCATE emptied table" "0"

# ---------------------------------------------------------------------------
# Results
# ---------------------------------------------------------------------------
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
TOTAL=$((PASS + FAIL))
echo -e "  Tests: $TOTAL  ${GREEN}Pass: $PASS${NC}  ${RED}Fail: $FAIL${NC}"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
[ "$FAIL" -eq 0 ]
