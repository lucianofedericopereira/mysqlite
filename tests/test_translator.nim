## Unit tests for SQL translation (translator.nim).
## Run with: nim c -r tests/test_translator.nim
## Or via:   nimble test

import std/[unittest, strutils]
import ../src/translator

# ---------------------------------------------------------------------------
# transformSQL — low-level SQL mutation tests
# ---------------------------------------------------------------------------

suite "MySQL string escapes":
  test "backslash-quote → double single-quote":
    check transformSQL("INSERT INTO t VALUES ('it\\'s')") == "INSERT INTO t VALUES ('it''s')"

  test "\\n inside string → real newline":
    let r = transformSQL("INSERT INTO t VALUES ('line1\\nline2')")
    check '\n' in r

  test "\\\\ → single backslash":
    let r = transformSQL("SELECT 'a\\\\b'")
    check r == "SELECT 'a\\b'"

  test "escapes don't touch outside-string backslashes":
    # A column named like 'foo' with no backslash — unchanged
    check transformSQL("SELECT foo FROM t") == "SELECT foo FROM t"

suite "FROM dual":
  test "SELECT 1 FROM dual → SELECT 1":
    check transformSQL("SELECT 1 FROM dual") == "SELECT 1"

  test "SELECT expr FROM dual WHERE":
    let r = transformSQL("SELECT 1+1 FROM dual WHERE 1=1")
    check "dual" notin r.toLowerAscii

suite "INSERT IGNORE":
  test "INSERT IGNORE → INSERT OR IGNORE":
    check transformSQL("INSERT IGNORE INTO t VALUES (1)") ==
          "INSERT OR IGNORE INTO t VALUES (1)"

  test "lowercase insert ignore":
    check transformSQL("insert ignore into t values (1)") ==
          "INSERT OR IGNORE into t values (1)"

suite "TRUNCATE TABLE":
  test "TRUNCATE TABLE → DELETE FROM":
    let r = transformSQL("TRUNCATE TABLE users")
    check r.startsWith("DELETE FROM")
    check "users" in r

suite "ON DUPLICATE KEY UPDATE":
  test "VALUES() form → excluded.col":
    let r = transformSQL(
      "INSERT INTO t (a,b) VALUES (1,2) ON DUPLICATE KEY UPDATE a=VALUES(a), b=VALUES(b)")
    check "ON CONFLICT" in r
    check "excluded.a" in r
    check "excluded.b" in r

suite "IF() → CASE WHEN":
  test "simple IF":
    let r = transformSQL("SELECT IF(x > 0, 'pos', 'neg') FROM t")
    check "CASE WHEN" in r
    check "THEN" in r
    check "ELSE" in r

suite "CONVERT() transformations":
  test "CONVERT(expr USING charset) → expr only":
    let r = transformSQL("SELECT CONVERT(name USING utf8) FROM t")
    check "USING" notin r
    check "name" in r

  test "CONVERT(expr, CHAR) → CAST AS TEXT":
    let r = transformSQL("SELECT CONVERT(id, CHAR) FROM t")
    check "CAST" in r
    check "TEXT" in r

suite "EXTRACT()":
  test "EXTRACT(YEAR FROM date_col)":
    let r = transformSQL("SELECT EXTRACT(YEAR FROM created_at) FROM t")
    check "YEAR(" in r
    check "created_at" in r

suite "DATE_ADD / DATE_SUB":
  test "DATE_ADD with DAY interval":
    let r = transformSQL("SELECT DATE_ADD('2024-01-01', INTERVAL 7 DAY)")
    check "datetime(" in r
    check "+7 day" in r.toLowerAscii

  test "DATE_SUB with MONTH interval":
    let r = transformSQL("SELECT DATE_SUB(created, INTERVAL 1 MONTH)")
    check "datetime(" in r
    check "-1 month" in r.toLowerAscii

suite "FOR UPDATE / LOCK IN SHARE MODE":
  test "SELECT ... FOR UPDATE stripped":
    let r = transformSQL("SELECT * FROM t WHERE id=1 FOR UPDATE")
    check "FOR UPDATE" notin r

  test "LOCK IN SHARE MODE stripped":
    let r = transformSQL("SELECT * FROM t LOCK IN SHARE MODE")
    check "LOCK IN SHARE MODE" notin r

suite "LIKE backslash unescape":
  test r"LIKE '\_prefix%' → LIKE '_prefix%'":
    let r = transformSQL(r"SELECT * FROM t WHERE name LIKE '\_test%'")
    check r"\_" notin r
    check "'_test%'" in r

  test r"LIKE '\_%' transient pattern":
    let r = transformSQL(r"DELETE FROM wp_options WHERE option_name LIKE '\_transient\_%'")
    check r"\_" notin r

suite "JSON operators":
  test "col->>'$.key' → json_unquote(json_extract(...))":
    let r = transformSQL("SELECT data->>'$.name' FROM t")
    check "json_unquote" in r
    check "json_extract" in r

  test "col->'$.key' → json_extract(...)":
    let r = transformSQL("SELECT data->'$.name' FROM t")
    check "json_extract" in r
    check "json_unquote" notin r

  test "HTML comment --> not treated as JSON operator":
    # Gutenberg content: <!-- /wp:paragraph --> must not be corrupted
    let src = "INSERT INTO t VALUES ('<!-- /wp:paragraph -->')"
    let r = transformSQL(src)
    check "json_extract" notin r
    check "<!-- /wp:paragraph -->" in r

suite "Query hints":
  test "SQL_NO_CACHE stripped":
    let r = transformSQL("SELECT SQL_NO_CACHE * FROM t")
    check "SQL_NO_CACHE" notin r

  test "INSERT DELAYED → INSERT":
    let r = transformSQL("INSERT DELAYED INTO t VALUES (1)")
    check "DELAYED" notin r

suite "START TRANSACTION":
  test "START TRANSACTION → BEGIN":
    check transformSQL("START TRANSACTION") == "BEGIN"

  test "START TRANSACTION READ ONLY → BEGIN":
    check transformSQL("START TRANSACTION READ ONLY") == "BEGIN"

# ---------------------------------------------------------------------------
# translate() — routing and dispatch tests
# ---------------------------------------------------------------------------

suite "translate() routing":
  test "empty → qkOK":
    check translate("").kind == qkOK

  test "SET @var → qkOK":
    check translate("SET @user = 'x'").kind == qkOK

  test "SET NAMES → qkOK":
    check translate("SET NAMES utf8mb4").kind == qkOK

  test "USE db → qkUseDb":
    let r = translate("USE mydb")
    check r.kind == qkUseDb
    check r.table == "mydb"

  test "SHOW TABLES → qkShowTables":
    check translate("SHOW TABLES").kind == qkShowTables

  test "SHOW FULL TABLES → qkShowTables param=full":
    let r = translate("SHOW FULL TABLES")
    check r.kind == qkShowTables
    check r.param == "full"

  test "SHOW TABLES LIKE pattern":
    let r = translate("SHOW TABLES LIKE 'wp_%'")
    check r.kind == qkShowTables
    check "wp_" in r.param

  test "SHOW DATABASES → qkShowDatabases":
    check translate("SHOW DATABASES").kind == qkShowDatabases

  test "SHOW VARIABLES → qkShowVariables":
    check translate("SHOW VARIABLES").kind == qkShowVariables

  test "SHOW COLUMNS → qkShowColumns":
    let r = translate("SHOW COLUMNS FROM users")
    check r.kind == qkShowColumns
    check r.table == "users"

  test "SHOW CREATE TABLE → qkShowCreateTable":
    let r = translate("SHOW CREATE TABLE users")
    check r.kind == qkShowCreateTable
    check r.table == "users"

  test "SHOW WARNINGS → qkShowWarnings":
    check translate("SHOW WARNINGS").kind == qkShowWarnings

  test "SHOW COLLATION → qkShowCollation":
    check translate("SHOW COLLATION").kind == qkShowCollation

  test "LOCK TABLES → qkOK":
    check translate("LOCK TABLES t READ").kind == qkOK

  test "UNLOCK TABLES → qkOK":
    check translate("UNLOCK TABLES").kind == qkOK

  test "multi-table DELETE → qkOK":
    check translate("DELETE a, b FROM wp_options a, wp_options b WHERE a.option_id = b.option_id").kind == qkOK

  test "regular SELECT → qkSQL":
    let r = translate("SELECT * FROM users")
    check r.kind == qkSQL
    check "SELECT" in r.sql

  test "INSERT → qkSQL":
    let r = translate("INSERT INTO t (a) VALUES (1)")
    check r.kind == qkSQL

# ---------------------------------------------------------------------------
# transformCreateTable — schema translation
# ---------------------------------------------------------------------------

suite "CREATE TABLE translation":
  test "AUTO_INCREMENT stripped":
    let r = transformCreateTable(
      "CREATE TABLE t (id INT NOT NULL AUTO_INCREMENT, PRIMARY KEY (id))")
    check "AUTO_INCREMENT" notin r

  test "UNSIGNED stripped from column def":
    let r = transformCreateTable("CREATE TABLE t (n INT UNSIGNED NOT NULL)")
    check "UNSIGNED" notin r

  test "VARCHAR → TEXT":
    let r = transformCreateTable("CREATE TABLE t (name VARCHAR(255) NOT NULL)")
    check "TEXT" in r

  test "ENGINE/CHARSET table options stripped":
    let r = transformCreateTable(
      "CREATE TABLE t (id INT) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4")
    check "ENGINE" notin r
    check "CHARSET" notin r

  test "TINYINT → INTEGER":
    let r = transformCreateTable("CREATE TABLE t (flag TINYINT(1) NOT NULL DEFAULT 0)")
    check "INTEGER" in r

  test "DATETIME → TEXT":
    let r = transformCreateTable("CREATE TABLE t (created DATETIME NOT NULL)")
    check "TEXT" in r
    check "DATETIME" notin r

  test "ENUM → TEXT":
    let r = transformCreateTable("CREATE TABLE t (status ENUM('active','inactive'))")
    check "TEXT" in r
    check "ENUM" notin r
