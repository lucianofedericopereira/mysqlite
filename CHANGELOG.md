# Changelog

## 0.1.1 — SQLite driver migration

### Changed
- **Replaced `db_connector` with `nim-sqlite3-abi`** (`sqlite3_abi >= 3.52.0`):
  the bundled SQLite amalgamation replaces the system `libsqlite3`, giving
  reproducible builds with a pinned SQLite version (3.52.0) regardless of the
  host distro or macOS version.
- **Compile-time SQLite flags** applied to the amalgamation:
  `-DSQLITE_ENABLE_FTS5`, `-DSQLITE_ENABLE_RTREE`, `-DSQLITE_THREADSAFE=1`.
  JSON functions are built-in since SQLite 3.38 and require no flag.
- **`src/sqlite.nim`** (new) — single import boundary for `sqlite3_abi`; exposes
  lifecycle procs, parameterised helpers (`execBound`, `queryBound`, `getValue`),
  and the callback types (`SqliteScalarCb`, `SqliteStepCb`, `SqliteFinalCb`) used
  by the custom-function layer.

## 0.1.0 — Initial release

### Added
- `tests/test_translator.nim` — Nim unit tests for SQL translation (`nimble test`)
- `tests/test_compat.sh` — end-to-end SQL compatibility test suite via PHP mysqli (`nimble compat`)
- `README.md` — project overview, build instructions, SQL compatibility table
- `.gitignore` — covers build artifacts, SQLite files, WordPress test downloads

### Fixed
- **O(n²) performance bug** in `transformSQL`: `toLowerAscii()` was called inside
  character-scan loops (`nowFix`, `convertFix`, `ifTranslate`, `extractTranslate`),
  making large INSERTs (WordPress theme patterns, RSS feeds) hang. Moved outside loops.
- **`/wp-admin/` not rendering**: PHP router always dispatched to root `index.php`
  instead of the directory's own `index.php`. Fixed to check for real `index.php`
  in the target directory first.
- **RSS feed INSERT rejected**: PHP's mysqlnd `net_cmd_buffer_size` defaulted to 4 KB,
  too small for large serialized feed payloads. PHP now started with
  `-d mysqlnd.net_cmd_buffer_size=16777216`.

## 0.1.0 — Initial release

### Added
- MySQL wire protocol server (Protocol 41): handshake, auth, `COM_QUERY`,
  `COM_STMT_PREPARE/EXECUTE/CLOSE/RESET`
- Compression protocol (`CLIENT_COMPRESS`)
- Raw SQLite C API backend — bypasses Nim `db_connector` `?`-counting bug;
  column metadata populated before stepping (fixes zero-row `SELECT` with PHP)
- SQL translator covering:
  - MySQL string escapes (`\'` → `''`, `\n`, `\t`, `\\`, `\"`)
  - `CREATE TABLE`: type mapping, `KEY`/`INDEX` → `CREATE INDEX`, strip `ENGINE`/`CHARSET`
  - `FULLTEXT INDEX` → FTS5 virtual table + 3 sync triggers
  - `ALTER TABLE`: `MODIFY`/`CHANGE` (table reconstruction), `ADD`/`DROP INDEX`
  - `ON DUPLICATE KEY UPDATE` → `ON CONFLICT DO UPDATE SET`
  - `GROUP_CONCAT` with `ORDER BY`/`SEPARATOR`
  - `DATE_ADD`/`DATE_SUB` with `INTERVAL`
  - `IF(cond,a,b)` → `CASE WHEN`
  - `CONVERT(expr USING charset)` → `expr`
  - `TRUNCATE TABLE` → `DELETE FROM`
  - `INSERT IGNORE` → `INSERT OR IGNORE`
  - `FOR UPDATE` / `LOCK IN SHARE MODE` → stripped
  - `JSON_ARRAYAGG` / `JSON_OBJECTAGG` aliases
  - String-aware `->` / `->>` JSON operators (skips quoted content)
  - `SELECT INTO OUTFILE/DUMPFILE` → stripped
  - `CREATE VIEW` / `CREATE TRIGGER` (strip `DEFINER`, `ALGORITHM`)
  - Multi-statement split on `;` outside strings
  - Multi-table `DELETE` → `qkOK`
  - `LIKE` backslash unescape (`\_` → `_`, `\%` → `%`)
  - `FROM dual` → stripped
- 30+ custom SQLite functions: `DATE_FORMAT`, `SUBSTRING_INDEX`, `FIND_IN_SET`,
  `FIELD`, `FROM_UNIXTIME`, `UNIX_TIMESTAMP`, `DATEDIFF`, `LPAD`, `RPAD`, `MD5`,
  `REPEAT`, `STRCMP`, `TIMESTAMPDIFF`, `CONVERT_TZ`, `VERSION`, `DATABASE`, `USER`,
  `CURRENT_USER`, `CONNECTION_ID`, `ROW_COUNT`, `LAST_INSERT_ID`, JSON functions,
  `REGEXP`, `REGEXP_LIKE`
- `SHOW` commands: `TABLES`, `COLUMNS`, `INDEX`, `VARIABLES`, `CREATE TABLE`,
  `CREATE VIEW`, `TABLE STATUS`, `DATABASES`, `COLLATION`, `CHARSET`, `ENGINES`,
  `GRANTS`, `TRIGGERS`, `PROCESSLIST`, `WARNINGS`, `PROCEDURE STATUS`
- `INFORMATION_SCHEMA` virtual handlers: `TABLES`, `COLUMNS`, `STATISTICS`,
  `SCHEMATA`, `VIEWS`, `ROUTINES`, `TABLE_CONSTRAINTS`, `TRIGGERS`,
  `REFERENTIAL_CONSTRAINTS`, `KEY_COLUMN_USAGE`
- Stored procedures: `CREATE PROCEDURE` / `CALL` / `DROP PROCEDURE` (Nim interpreter)
- Text-protocol prepared statements: `PREPARE` / `EXECUTE` / `DEALLOCATE` + `@vars`
- `LOCK`/`UNLOCK TABLES`, `FLUSH` → accepted
- WordPress integration test (`tests/wordpress/run.sh`): full unattended install,
  frontend and wp-admin verified working
