## Handles one MySQL client connection: handshake → command loop.
import std/[asyncnet, asyncdispatch, strutils, strformat, logging, tables, sequtils]
import ./stats as stats
import db_connector/db_sqlite
import ./protocol
import ./translator
import ./backend
import ./config
import ./errors
import ./procs as procs

# ---------------------------------------------------------------------------
# Prepared statement tracking
# ---------------------------------------------------------------------------

type
  PreparedStmt* = object
    id*:        uint32
    sql*:       string          ## translated SQL with ? placeholders
    numParams*: int
    paramTypes*: seq[uint8]     ## cached MySQL type codes (updated on each execute)

# ---------------------------------------------------------------------------
# Connection state
# ---------------------------------------------------------------------------

const CLIENT_COMPRESS = 0x00000020u32

type
  Conn = ref object
    sock:          AsyncSocket
    sq:            uint8
    csq:           uint8    ## compression sequence counter
    b:             Backend
    id:            uint32
    autocommit:    bool     ## MySQL default: ON
    inTransaction: bool
    compressed:    bool     ## true after client negotiated compression
    stmts:         Table[uint32, PreparedStmt]
    nextStmtId:    uint32
    userVars:      Table[string, string]   ## @variable storage
    textStmts:     Table[string, string]   ## PREPARE name → SQL
    foundRows:     int64                   ## last SQL_CALC_FOUND_ROWS count
    affectedRows:  int64                   ## last DML affected row count (ROW_COUNT())
    lastInsertId:  int64                   ## last INSERT rowid (LAST_INSERT_ID())
    dbName:        string                  ## current database (USE db or COM_INIT_DB)

# ---------------------------------------------------------------------------
# Packet send helpers
# ---------------------------------------------------------------------------

proc send(c: Conn, data: string) {.async.} =
  if c.compressed:
    c.csq = await writePacketCompressed(c.sock, c.csq, c.sq, data)
  else:
    await writePacket(c.sock, c.sq, data)
  inc c.sq

proc sendOK(c: Conn, affected: int64 = 0, lastId: int64 = 0) {.async.} =
  await c.send(buildOK(affected, lastId))

proc sendMysqlErr(c: Conn, e: MysqlError) {.async.} =
  await c.send(buildErrPacket(e))

proc sendErr(c: Conn, msg: string, code: uint16 = ER_UNKNOWN_ERROR) {.async.} =
  await c.sendMysqlErr(mapSqliteError(msg))

proc sendEOF*(c: Conn) {.async.} =
  await c.send(buildEOF())

proc sendRS(c: Conn, cols: seq[tuple[name: string, typ: uint8]],
            rows: seq[seq[string]]) {.async.} =
  await c.send(lenEncInt(cols.len))
  for col in cols:
    await c.send(buildColumnDef(col.name, typ = col.typ))
  await c.send(buildEOF())
  for row in rows:
    var pkt = ""
    for field in row: pkt.add(lenEncStr(field))
    await c.send(pkt)
  await c.send(buildEOF())

# ---------------------------------------------------------------------------
# Fake MySQL variables
# ---------------------------------------------------------------------------

let fakeVars = {
  "version":                      "8.0.32",
  "version_comment":              "mysqlite",
  "version_compile_os":           "Linux",
  "version_compile_machine":      "x86_64",
  "sql_mode":                     "",
  "max_allowed_packet":           "67108864",
  "net_buffer_length":            "16384",
  "character_set_client":         "utf8mb4",
  "character_set_connection":     "utf8mb4",
  "character_set_results":        "utf8mb4",
  "character_set_server":         "utf8mb4",
  "character_set_database":       "utf8mb4",
  "collation_server":             "utf8mb4_unicode_ci",
  "collation_connection":         "utf8mb4_unicode_ci",
  "collation_database":           "utf8mb4_unicode_ci",
  "time_zone":                    "SYSTEM",
  "system_time_zone":             "UTC",
  "interactive_timeout":          "28800",
  "wait_timeout":                 "28800",
  "net_read_timeout":             "30",
  "net_write_timeout":            "60",
  "connect_timeout":              "10",
  "lower_case_table_names":       "0",
  "innodb_large_prefix":          "ON",
  "innodb_file_format":           "Barracuda",
  "innodb_strict_mode":           "ON",
  "performance_schema":           "0",
  "autocommit":                   "1",
  "tx_isolation":                 "REPEATABLE-READ",
  "transaction_isolation":        "REPEATABLE-READ",
  "have_ssl":                     "DISABLED",
  "have_openssl":                 "DISABLED",
  "query_cache_type":             "OFF",
  "query_cache_size":             "0",
  "ft_min_word_len":              "4",
  "innodb_version":               "8.0.32",
  "protocol_version":             "10",
  "hostname":                     "localhost",
  "explicit_defaults_for_timestamp": "ON",
  "log_bin":                      "OFF",
  "foreign_key_checks":           "1",
  "unique_checks":                "1",
  "sql_auto_is_null":             "0",
  "div_precision_increment":      "4",
  "group_concat_max_len":         "1024",
  "max_connections":              "151",
  "thread_stack":                 "1048576",
  "tmp_table_size":               "16777216",
  "max_heap_table_size":          "16777216",
  "sort_buffer_size":             "262144",
  "read_buffer_size":             "131072",
  "read_rnd_buffer_size":         "262144",
  "join_buffer_size":             "262144",
}.toTable()

proc fakeVar(name: string): string =
  let key = name.toLowerAscii()
              .replace("@@session.", "").replace("@@global.", "").replace("@@", "")
              .strip(chars = {'`', '"', '\''})
  fakeVars.getOrDefault(key, "")

# ---------------------------------------------------------------------------
# Transaction helpers
# ---------------------------------------------------------------------------

proc beginTx(c: Conn) {.async.} =
  if not c.inTransaction:
    c.b.db.exec(sql"BEGIN")
    c.inTransaction = true

proc commitTx(c: Conn) {.async.} =
  if c.inTransaction:
    c.b.db.exec(sql"COMMIT")
    c.inTransaction = false

proc rollbackTx(c: Conn) {.async.} =
  if c.inTransaction:
    c.b.db.exec(sql"ROLLBACK")
    c.inTransaction = false

proc autoBegin(c: Conn) =
  ## In autocommit=OFF mode, start a transaction implicitly before each DML.
  if not c.autocommit and not c.inTransaction:
    c.b.db.exec(sql"BEGIN")
    c.inTransaction = true

# ---------------------------------------------------------------------------
# SHOW / SELECT @@ handlers
# ---------------------------------------------------------------------------

proc mysqlLikeMatch(s, pattern: string, si, pi: int): bool =
  ## Recursive MySQL LIKE matcher (case-insensitive, % = any, _ = one char).
  if pi >= pattern.len: return si >= s.len
  if pattern[pi] == '%':
    if pi + 1 >= pattern.len: return true
    for k in si .. s.len:
      if mysqlLikeMatch(s, pattern, k, pi + 1): return true
    return false
  elif pattern[pi] == '_':
    if si >= s.len: return false
    return mysqlLikeMatch(s, pattern, si + 1, pi + 1)
  else:
    if si >= s.len or s[si] != pattern[pi]: return false
    return mysqlLikeMatch(s, pattern, si + 1, pi + 1)

proc likeFilter(names: seq[string], pattern: string): seq[string] =
  if pattern.len == 0: return names
  let pl = pattern.toLowerAscii()
  for n in names:
    if mysqlLikeMatch(n.toLowerAscii(), pl, 0, 0): result.add(n)

proc handleShowTables(c: Conn, param: string = "") {.async.} =
  let full    = param.startsWith("full")
  let pattern = if full and param.len > 5: param[5 .. ^1] else:
                if not full: param else: ""
  if full:
    let items   = c.b.tableListFull()
    let matched = if pattern.len > 0:
                    items.filterIt(mysqlLikeMatch(it.name.toLowerAscii(),
                                                  pattern.toLowerAscii(), 0, 0))
                  else: items
    await c.sendRS(@[
      (name: "Tables_in_mysqlite", typ: MYSQL_TYPE_VARSTR),
      (name: "Table_type",         typ: MYSQL_TYPE_VARSTR),
    ], matched.mapIt(@[it.name, it.ttype]))
  else:
    let tables  = c.b.tableList()
    let matched = likeFilter(tables, pattern)
    await c.sendRS(@[(name: "Tables_in_mysqlite", typ: MYSQL_TYPE_VARSTR)],
                   matched.mapIt(@[it]))

proc handleShowColumns(c: Conn, table: string, full: bool = false) {.async.} =
  let info = c.b.tableInfo(table)
  let cols = if full: @[
    (name: "Field",      typ: MYSQL_TYPE_VARSTR),
    (name: "Type",       typ: MYSQL_TYPE_VARSTR),
    (name: "Collation",  typ: MYSQL_TYPE_VARSTR),
    (name: "Null",       typ: MYSQL_TYPE_VARSTR),
    (name: "Key",        typ: MYSQL_TYPE_VARSTR),
    (name: "Default",    typ: MYSQL_TYPE_VARSTR),
    (name: "Extra",      typ: MYSQL_TYPE_VARSTR),
    (name: "Privileges", typ: MYSQL_TYPE_VARSTR),
    (name: "Comment",    typ: MYSQL_TYPE_VARSTR),
  ] else: @[
    (name: "Field",   typ: MYSQL_TYPE_VARSTR),
    (name: "Type",    typ: MYSQL_TYPE_VARSTR),
    (name: "Null",    typ: MYSQL_TYPE_VARSTR),
    (name: "Key",     typ: MYSQL_TYPE_VARSTR),
    (name: "Default", typ: MYSQL_TYPE_VARSTR),
    (name: "Extra",   typ: MYSQL_TYPE_VARSTR),
  ]
  var rows: seq[seq[string]]
  for col in info:
    let nullable = if col.notnull: "NO" else: "YES"
    let key      = if col.pk > 0: "PRI" else: ""
    let extra    = if col.pk == 1 and col.typ.toLowerAscii() == "integer": "auto_increment" else: ""
    if full:
      rows.add(@[col.name, col.typ, "utf8mb4_unicode_ci", nullable, key,
                 col.dflt, extra, "select,insert,update,references", ""])
    else:
      rows.add(@[col.name, col.typ, nullable, key, col.dflt, extra])
  await c.sendRS(cols, rows)

proc handleShowIndex(c: Conn, table: string) {.async.} =
  let cols = @[
    (name: "Table",        typ: MYSQL_TYPE_VARSTR),
    (name: "Non_unique",   typ: MYSQL_TYPE_VARSTR),
    (name: "Key_name",     typ: MYSQL_TYPE_VARSTR),
    (name: "Seq_in_index", typ: MYSQL_TYPE_VARSTR),
    (name: "Column_name",  typ: MYSQL_TYPE_VARSTR),
    (name: "Collation",    typ: MYSQL_TYPE_VARSTR),
    (name: "Cardinality",  typ: MYSQL_TYPE_VARSTR),
    (name: "Index_type",   typ: MYSQL_TYPE_VARSTR),
    (name: "Null",         typ: MYSQL_TYPE_VARSTR),
  ]
  var rows: seq[seq[string]]
  # Add PRIMARY KEY rows from table_info (SQLite index_list omits PKs)
  var pkSeq = 0
  for col in c.b.tableInfo(table):
    if col.pk > 0:
      inc pkSeq
      rows.add(@[table, "0", "PRIMARY", $col.pk, col.name, "A", "0", "BTREE", ""])
  # Add regular indexes
  for idx in c.b.indexList(table):
    let nonUnique = if idx.unique: "0" else: "1"
    let colNames = c.b.indexColumns(idx.name)
    if colNames.len == 0:
      rows.add(@[table, nonUnique, idx.name, "1", "", "A", "0", "BTREE", "YES"])
    else:
      for i, colName in colNames:
        rows.add(@[table, nonUnique, idx.name, $(i+1), colName, "A", "0", "BTREE", "YES"])
  await c.sendRS(cols, rows)

proc handleShowVariables(c: Conn, pattern: string) {.async.} =
  let pat = pattern.replace("%", "").toLowerAscii()
  var rows: seq[seq[string]]
  for k, v in fakeVars:
    if pat == "" or k.contains(pat):
      rows.add(@[k, v])
  await c.sendRS(@[
    (name: "Variable_name", typ: MYSQL_TYPE_VARSTR),
    (name: "Value",         typ: MYSQL_TYPE_VARSTR),
  ], rows)

proc handleShowTableStatus(c: Conn, pattern: string) {.async.} =
  let cols = @[
    (name: "Name",            typ: MYSQL_TYPE_VARSTR),
    (name: "Engine",          typ: MYSQL_TYPE_VARSTR),
    (name: "Version",         typ: MYSQL_TYPE_VARSTR),
    (name: "Row_format",      typ: MYSQL_TYPE_VARSTR),
    (name: "Rows",            typ: MYSQL_TYPE_VARSTR),
    (name: "Avg_row_length",  typ: MYSQL_TYPE_VARSTR),
    (name: "Data_length",     typ: MYSQL_TYPE_VARSTR),
    (name: "Max_data_length", typ: MYSQL_TYPE_VARSTR),
    (name: "Index_length",    typ: MYSQL_TYPE_VARSTR),
    (name: "Data_free",       typ: MYSQL_TYPE_VARSTR),
    (name: "Auto_increment",  typ: MYSQL_TYPE_VARSTR),
    (name: "Create_time",     typ: MYSQL_TYPE_VARSTR),
    (name: "Update_time",     typ: MYSQL_TYPE_VARSTR),
    (name: "Check_time",      typ: MYSQL_TYPE_VARSTR),
    (name: "Collation",       typ: MYSQL_TYPE_VARSTR),
    (name: "Checksum",        typ: MYSQL_TYPE_VARSTR),
    (name: "Create_options",  typ: MYSQL_TYPE_VARSTR),
    (name: "Comment",         typ: MYSQL_TYPE_VARSTR),
  ]
  var rows: seq[seq[string]]
  for tbl in c.b.tableList():
    if pattern != "" and not tbl.toLowerAscii().contains(pattern.toLowerAscii()):
      continue
    var rowCount = "0"
    try:
      let r = c.b.query("SELECT COUNT(*) FROM \"" & tbl & "\"")
      if r.rows.len > 0: rowCount = r.rows[0][0]
    except: discard
    rows.add(@[tbl, "SQLite", "10", "Dynamic", rowCount, "0", "0", "0", "0", "0",
               "", "", "", "", "utf8mb4_unicode_ci", "", "", ""])
  await c.sendRS(cols, rows)

proc handleShowCollation(c: Conn) {.async.} =
  await c.sendRS(@[
    (name: "Collation",  typ: MYSQL_TYPE_VARSTR),
    (name: "Charset",    typ: MYSQL_TYPE_VARSTR),
    (name: "Id",         typ: MYSQL_TYPE_VARSTR),
    (name: "Default",    typ: MYSQL_TYPE_VARSTR),
    (name: "Compiled",   typ: MYSQL_TYPE_VARSTR),
    (name: "Sortlen",    typ: MYSQL_TYPE_VARSTR),
  ], @[
    @["utf8mb4_unicode_ci", "utf8mb4", "224", "Yes", "Yes", "8"],
    @["utf8mb4_general_ci", "utf8mb4", "45",  "No",  "Yes", "1"],
    @["utf8_general_ci",    "utf8",    "33",  "Yes", "Yes", "1"],
    @["latin1_swedish_ci",  "latin1",  "8",   "Yes", "Yes", "1"],
    @["binary",             "binary",  "63",  "Yes", "Yes", "1"],
  ])

proc handleShowCharset(c: Conn) {.async.} =
  await c.sendRS(@[
    (name: "Charset",     typ: MYSQL_TYPE_VARSTR),
    (name: "Description", typ: MYSQL_TYPE_VARSTR),
    (name: "Default collation", typ: MYSQL_TYPE_VARSTR),
    (name: "Maxlen",      typ: MYSQL_TYPE_VARSTR),
  ], @[
    @["utf8mb4", "UTF-8 Unicode",   "utf8mb4_unicode_ci", "4"],
    @["utf8",    "UTF-8 Unicode",   "utf8_general_ci",    "3"],
    @["latin1",  "cp1252 West European", "latin1_swedish_ci", "1"],
    @["binary",  "Binary pseudo charset", "binary",       "1"],
  ])

proc handleShowEngines(c: Conn) {.async.} =
  await c.sendRS(@[
    (name: "Engine",       typ: MYSQL_TYPE_VARSTR),
    (name: "Support",      typ: MYSQL_TYPE_VARSTR),
    (name: "Comment",      typ: MYSQL_TYPE_VARSTR),
    (name: "Transactions", typ: MYSQL_TYPE_VARSTR),
    (name: "XA",           typ: MYSQL_TYPE_VARSTR),
    (name: "Savepoints",   typ: MYSQL_TYPE_VARSTR),
  ], @[
    @["SQLite",  "DEFAULT", "mysqlite SQLite backend", "YES", "NO", "YES"],
    @["InnoDB",  "YES",     "Supports transactions",   "YES", "YES", "YES"],
    @["MyISAM",  "YES",     "Non-transactional engine","NO",  "NO",  "NO"],
    @["MEMORY",  "YES",     "Hash based, in memory",   "NO",  "NO",  "NO"],
  ])

proc handleShowGrants(c: Conn) {.async.} =
  await c.sendRS(@[(name: "Grants for root@localhost", typ: MYSQL_TYPE_VARSTR)], @[
    @["GRANT ALL PRIVILEGES ON *.* TO 'root'@'localhost' WITH GRANT OPTION"],
  ])

proc handleShowCreateProc(c: Conn, name: string) {.async.} =
  let (params, body) = c.b.loadProc(name)
  let createSql = if body.len > 0:
    "CREATE PROCEDURE `" & name & "`(" & params & ") " & body
  else: ""
  await c.sendRS(@[
    (name: "Procedure",              typ: MYSQL_TYPE_VARSTR),
    (name: "sql_mode",               typ: MYSQL_TYPE_VARSTR),
    (name: "Create Procedure",       typ: MYSQL_TYPE_BLOB),
    (name: "character_set_client",   typ: MYSQL_TYPE_VARSTR),
    (name: "collation_connection",   typ: MYSQL_TYPE_VARSTR),
    (name: "Database Collation",     typ: MYSQL_TYPE_VARSTR),
  ], @[@[name, "", createSql, "utf8mb4", "utf8mb4_unicode_ci", "utf8mb4_unicode_ci"]])

proc handleShowCreateTrigger(c: Conn, name: string) {.async.} =
  var sqlDef = ""
  try:
    let r = c.b.query("SELECT sql FROM sqlite_master WHERE type='trigger' AND name='" &
                       name.replace("'", "''") & "'")
    if r.rows.len > 0: sqlDef = r.rows[0][0]
  except: discard
  await c.sendRS(@[
    (name: "Trigger",              typ: MYSQL_TYPE_VARSTR),
    (name: "sql_mode",             typ: MYSQL_TYPE_VARSTR),
    (name: "SQL Original Statement", typ: MYSQL_TYPE_BLOB),
    (name: "character_set_client", typ: MYSQL_TYPE_VARSTR),
    (name: "collation_connection", typ: MYSQL_TYPE_VARSTR),
    (name: "Database Collation",   typ: MYSQL_TYPE_VARSTR),
    (name: "Created",              typ: MYSQL_TYPE_VARSTR),
  ], @[@[name, "", sqlDef, "utf8mb4", "utf8mb4_unicode_ci", "utf8mb4_unicode_ci", ""]])

proc handleShowProcesslist(c: Conn) {.async.} =
  await c.sendRS(@[
    (name: "Id",      typ: MYSQL_TYPE_VARSTR),
    (name: "User",    typ: MYSQL_TYPE_VARSTR),
    (name: "Host",    typ: MYSQL_TYPE_VARSTR),
    (name: "db",      typ: MYSQL_TYPE_VARSTR),
    (name: "Command", typ: MYSQL_TYPE_VARSTR),
    (name: "Time",    typ: MYSQL_TYPE_VARSTR),
    (name: "State",   typ: MYSQL_TYPE_VARSTR),
    (name: "Info",    typ: MYSQL_TYPE_VARSTR),
  ], @[@[$c.id, "root", "localhost", "mysqlite", "Query", "0", "", ""]])

proc handleShowTriggers(c: Conn) {.async.} =
  await c.sendRS(@[
    (name: "Trigger",   typ: MYSQL_TYPE_VARSTR),
    (name: "Event",     typ: MYSQL_TYPE_VARSTR),
    (name: "Table",     typ: MYSQL_TYPE_VARSTR),
    (name: "Statement", typ: MYSQL_TYPE_VARSTR),
    (name: "Timing",    typ: MYSQL_TYPE_VARSTR),
    (name: "Created",   typ: MYSQL_TYPE_VARSTR),
    (name: "sql_mode",  typ: MYSQL_TYPE_VARSTR),
    (name: "Definer",   typ: MYSQL_TYPE_VARSTR),
    (name: "character_set_client",    typ: MYSQL_TYPE_VARSTR),
    (name: "collation_connection",    typ: MYSQL_TYPE_VARSTR),
    (name: "Database Collation",      typ: MYSQL_TYPE_VARSTR),
  ], @[])

proc handleShowCreateTable(c: Conn, table: string, isView: bool = false) {.async.} =
  if isView:
    await c.sendRS(@[
      (name: "View",               typ: MYSQL_TYPE_VARSTR),
      (name: "Create View",        typ: MYSQL_TYPE_BLOB),
      (name: "character_set_client", typ: MYSQL_TYPE_VARSTR),
      (name: "collation_connection", typ: MYSQL_TYPE_VARSTR),
    ], @[@[table, c.b.tableSchema(table), "utf8mb4", "utf8mb4_unicode_ci"]])
  else:
    await c.sendRS(@[
      (name: "Table",        typ: MYSQL_TYPE_VARSTR),
      (name: "Create Table", typ: MYSQL_TYPE_BLOB),
    ], @[@[table, c.b.tableSchema(table)]])

proc evalSelectExpr(expr: string): string =
  ## Evaluate a single SELECT expression for handleSelectVars.
  ## Handles @@ vars, string literals, numeric literals, and NULL.
  let e = expr.strip()
  let el = e.toLowerAscii()
  if el == "null": return ""
  if e.len >= 2 and e[0] in {'\'', '"'} and e[^1] == e[0]:
    return e[1 ..< ^1]   # string literal
  if el.startsWith("@@"):
    return fakeVar(e)
  # Try numeric
  try: discard parseInt(e); return e except: discard
  try: discard parseFloat(e); return e except: discard
  return fakeVar(e)  # last resort (handles bare var names)

proc handleSelectVars(c: Conn, sqlStr: string) {.async.} =
  let low  = sqlStr.toLowerAscii()
  let sel  = low.find("select")
  let rest = sqlStr[sel + 6 .. ^1].strip()
  # Stop at FROM/WHERE/LIMIT if present
  var exprPart = rest
  for kw in [" from ", " where ", " limit ", " order ", " group "]:
    let idx = low.find(kw, sel + 6)
    if idx > 0 and idx < exprPart.len + sel + 6:
      exprPart = sqlStr[sel + 6 ..< idx].strip()
      break
  let parts = exprPart.split(",")
  var colNames: seq[string]
  var values:   seq[string]
  for part in parts:
    let p     = part.strip()
    let asIdx = p.toLowerAscii().find(" as ")
    let expr  = if asIdx >= 0: p[0..<asIdx].strip() else: p
    let alias = if asIdx >= 0: p[asIdx + 4 .. ^1].strip(chars = {'`', '"', '\''}) else: expr
    colNames.add(alias)
    values.add(evalSelectExpr(expr))
  let cols = colNames.mapIt((name: it, typ: MYSQL_TYPE_VARSTR))
  await c.sendRS(cols, @[values])

# ---------------------------------------------------------------------------
# Fake mysql.* system table handlers
# ---------------------------------------------------------------------------

proc handleMysqlSystemTable(c: Conn, sqlStr: string) {.async.} =
  let low = sqlStr.toLowerAscii()
  if "mysql.user" in low or "mysql`.`user" in low:
    await c.sendRS(@[
      (name: "Host",                  typ: MYSQL_TYPE_VARSTR),
      (name: "User",                  typ: MYSQL_TYPE_VARSTR),
      (name: "Select_priv",           typ: MYSQL_TYPE_VARSTR),
      (name: "Insert_priv",           typ: MYSQL_TYPE_VARSTR),
      (name: "Update_priv",           typ: MYSQL_TYPE_VARSTR),
      (name: "Delete_priv",           typ: MYSQL_TYPE_VARSTR),
      (name: "Create_priv",           typ: MYSQL_TYPE_VARSTR),
      (name: "Drop_priv",             typ: MYSQL_TYPE_VARSTR),
      (name: "Grant_priv",            typ: MYSQL_TYPE_VARSTR),
      (name: "Super_priv",            typ: MYSQL_TYPE_VARSTR),
      (name: "authentication_string", typ: MYSQL_TYPE_VARSTR),
      (name: "plugin",                typ: MYSQL_TYPE_VARSTR),
    ], @[@["localhost", "root", "Y", "Y", "Y", "Y", "Y", "Y", "Y", "Y",
           "", "mysql_native_password"]])
    return
  if "mysql.db" in low or "mysql`.`db" in low:
    await c.sendRS(@[
      (name: "Host",       typ: MYSQL_TYPE_VARSTR),
      (name: "Db",         typ: MYSQL_TYPE_VARSTR),
      (name: "User",       typ: MYSQL_TYPE_VARSTR),
      (name: "Select_priv",typ: MYSQL_TYPE_VARSTR),
    ], @[@["localhost", "%", "root", "Y"]])
    return
  await c.sendOK()

# ---------------------------------------------------------------------------
# INFORMATION_SCHEMA — WHERE filter helpers
# ---------------------------------------------------------------------------

proc isSchemaFilterCol(name: string): bool =
  ## Columns that identify which schema/catalog — always match (we have one DB).
  name in ["TABLE_SCHEMA","TABLE_CATALOG","CONSTRAINT_SCHEMA","CONSTRAINT_CATALOG",
           "INDEX_SCHEMA","TRIGGER_SCHEMA","TRIGGER_CATALOG","ROUTINE_SCHEMA",
           "ROUTINE_CATALOG","EVENT_OBJECT_SCHEMA"]

proc parseWhereFilters(sql: string): Table[string, seq[string]] =
  ## Extract col = 'val' and col IN ('v1',...) filters from WHERE clause.
  ## Returns uppercase col name → allowed values. Schema-identity cols are ignored.
  result = initTable[string, seq[string]]()
  let low = sql.toLowerAscii()
  let wi  = low.find(" where ")
  if wi < 0: return
  var i = wi + 7
  while i < sql.len:
    while i < sql.len and sql[i] in {' ','\t','\n','\r'}: inc i
    if i >= sql.len: break
    # Read identifier (allow table.col and backticks)
    let is0 = i
    while i < sql.len and sql[i] in {'a'..'z','A'..'Z','0'..'9','_','.','`'}: inc i
    var ident = sql[is0 ..< i].replace("`","")
    ident = ident.split('.')[^1].toUpperAscii()
    if ident.len == 0: inc i; continue
    while i < sql.len and sql[i] in {' ','\t'}: inc i
    if i >= sql.len: break
    if sql[i] == '=':
      inc i
      while i < sql.len and sql[i] in {' ','\t'}: inc i
      if i < sql.len and sql[i] in {'\'','"'}:
        let q = sql[i]; inc i; let s0 = i
        while i < sql.len and sql[i] != q: inc i
        if not isSchemaFilterCol(ident):
          if ident notin result: result[ident] = @[]
          result[ident].add(sql[s0 ..< i])
        if i < sql.len: inc i
    elif i + 3 <= sql.len and sql[i ..< i+2].toLowerAscii() == "in":
      inc i; inc i
      while i < sql.len and sql[i] in {' ','\t'}: inc i
      if i < sql.len and sql[i] == '(':
        inc i
        while i < sql.len and sql[i] != ')':
          while i < sql.len and sql[i] in {' ','\t',',','\n'}: inc i
          if i < sql.len and sql[i] in {'\'','"'}:
            let q = sql[i]; inc i; let s0 = i
            while i < sql.len and sql[i] != q: inc i
            if not isSchemaFilterCol(ident):
              if ident notin result: result[ident] = @[]
              result[ident].add(sql[s0 ..< i])
            if i < sql.len: inc i
          elif i < sql.len and sql[i] != ')': inc i
        if i < sql.len: inc i
    else:
      while i < sql.len and sql[i] notin {' ','\t','\n'}: inc i
    while i < sql.len and sql[i] in {' ','\t','\n','\r'}: inc i
    let rem = sql[i ..< min(i+4, sql.len)].toLowerAscii()
    if rem.startsWith("and"): inc i, 3
    elif rem.startsWith("or"): inc i, 2

proc applyFilters(rows: seq[seq[string]], colNames: seq[string],
                  filters: Table[string, seq[string]]): seq[seq[string]] =
  if filters.len == 0: return rows
  for row in rows:
    var pass = true
    for fCol, vals in filters:
      var ci = -1
      for i, c in colNames:
        if c.toUpperAscii() == fCol: ci = i; break
      if ci < 0 or ci >= row.len: continue
      let rv = row[ci].toLowerAscii()
      if not vals.anyIt(it.toLowerAscii() == rv): pass = false; break
    if pass: result.add(row)

# ---------------------------------------------------------------------------
# INFORMATION_SCHEMA handlers
# ---------------------------------------------------------------------------

proc handleInfoSchema(c: Conn, sqlStr: string) {.async.} =
  let low = sqlStr.toLowerAscii()
  let wf  = parseWhereFilters(sqlStr)   ## WHERE filters applied to every result

  # information_schema.tables
  if "information_schema.tables" in low or "information_schema`.`tables" in low:
    let cols = @[
      (name: "TABLE_CATALOG", typ: MYSQL_TYPE_VARSTR),
      (name: "TABLE_SCHEMA",  typ: MYSQL_TYPE_VARSTR),
      (name: "TABLE_NAME",    typ: MYSQL_TYPE_VARSTR),
      (name: "TABLE_TYPE",    typ: MYSQL_TYPE_VARSTR),
      (name: "ENGINE",        typ: MYSQL_TYPE_VARSTR),
      (name: "TABLE_ROWS",    typ: MYSQL_TYPE_VARSTR),
      (name: "DATA_LENGTH",   typ: MYSQL_TYPE_VARSTR),
      (name: "CREATE_TIME",   typ: MYSQL_TYPE_VARSTR),
    ]
    var rows: seq[seq[string]]
    for item in c.b.tableListFull():
      rows.add(@["def", c.dbName, item.name,
                 if item.ttype == "VIEW": "VIEW" else: "BASE TABLE",
                 "SQLite", "0", "0", ""])
    await c.sendRS(cols, applyFilters(rows, cols.mapIt(it.name), wf))
    return

  # information_schema.columns
  if "information_schema.columns" in low or "information_schema`.`columns" in low:
    let cols = @[
      (name: "TABLE_CATALOG",            typ: MYSQL_TYPE_VARSTR),
      (name: "TABLE_SCHEMA",             typ: MYSQL_TYPE_VARSTR),
      (name: "TABLE_NAME",               typ: MYSQL_TYPE_VARSTR),
      (name: "COLUMN_NAME",              typ: MYSQL_TYPE_VARSTR),
      (name: "ORDINAL_POSITION",         typ: MYSQL_TYPE_VARSTR),
      (name: "COLUMN_DEFAULT",           typ: MYSQL_TYPE_VARSTR),
      (name: "IS_NULLABLE",              typ: MYSQL_TYPE_VARSTR),
      (name: "DATA_TYPE",                typ: MYSQL_TYPE_VARSTR),
      (name: "CHARACTER_MAXIMUM_LENGTH", typ: MYSQL_TYPE_VARSTR),
      (name: "COLUMN_TYPE",              typ: MYSQL_TYPE_VARSTR),
      (name: "COLUMN_KEY",               typ: MYSQL_TYPE_VARSTR),
      (name: "EXTRA",                    typ: MYSQL_TYPE_VARSTR),
    ]
    var rows: seq[seq[string]]
    for tbl in c.b.tableList():
      for col in c.b.tableInfo(tbl):
        let nullable = if col.notnull: "NO" else: "YES"
        let key      = if col.pk > 0: "PRI" else: ""
        let extra    = if col.pk == 1 and col.typ.toLowerAscii() == "integer": "auto_increment" else: ""
        rows.add(@["def", c.dbName, tbl, col.name, $col.cid,
                   col.dflt, nullable, col.typ.toLowerAscii(), "",
                   col.typ, key, extra])
    await c.sendRS(cols, applyFilters(rows, cols.mapIt(it.name), wf))
    return

  # information_schema.statistics
  if "information_schema.statistics" in low or "information_schema`.`statistics" in low:
    let cols = @[
      (name: "TABLE_CATALOG", typ: MYSQL_TYPE_VARSTR),
      (name: "TABLE_SCHEMA",  typ: MYSQL_TYPE_VARSTR),
      (name: "TABLE_NAME",    typ: MYSQL_TYPE_VARSTR),
      (name: "NON_UNIQUE",    typ: MYSQL_TYPE_VARSTR),
      (name: "INDEX_SCHEMA",  typ: MYSQL_TYPE_VARSTR),
      (name: "INDEX_NAME",    typ: MYSQL_TYPE_VARSTR),
      (name: "SEQ_IN_INDEX",  typ: MYSQL_TYPE_VARSTR),
      (name: "COLUMN_NAME",   typ: MYSQL_TYPE_VARSTR),
      (name: "COLLATION",     typ: MYSQL_TYPE_VARSTR),
      (name: "CARDINALITY",   typ: MYSQL_TYPE_VARSTR),
      (name: "SUB_PART",      typ: MYSQL_TYPE_VARSTR),
      (name: "PACKED",        typ: MYSQL_TYPE_VARSTR),
      (name: "NULLABLE",      typ: MYSQL_TYPE_VARSTR),
      (name: "INDEX_TYPE",    typ: MYSQL_TYPE_VARSTR),
      (name: "COMMENT",       typ: MYSQL_TYPE_VARSTR),
      (name: "INDEX_COMMENT", typ: MYSQL_TYPE_VARSTR),
    ]
    var rows: seq[seq[string]]
    for tbl in c.b.tableList():
      # Synthetic PRIMARY KEY rows
      for col in c.b.tableInfo(tbl):
        if col.pk > 0:
          rows.add(@["def", c.dbName, tbl, "0", c.dbName,
                     "PRIMARY", $col.pk, col.name, "A", "0", "", "", "NO", "BTREE", "", ""])
      for idx in c.b.indexList(tbl):
        let nonUniq = if idx.unique: "0" else: "1"
        let idxCols = c.b.indexColumns(idx.name)
        if idxCols.len == 0:
          rows.add(@["def", c.dbName, tbl, nonUniq, c.dbName,
                     idx.name, "1", "", "A", "0", "", "", "YES", "BTREE", "", ""])
        else:
          for si, cn in idxCols:
            rows.add(@["def", c.dbName, tbl, nonUniq, c.dbName,
                       idx.name, $(si+1), cn, "A", "0", "", "", "YES", "BTREE", "", ""])
    await c.sendRS(cols, applyFilters(rows, cols.mapIt(it.name), wf))
    return

  # information_schema.key_column_usage
  if "information_schema.key_column_usage" in low or "information_schema`.`key_column_usage" in low:
    let cols = @[
      (name: "CONSTRAINT_CATALOG",          typ: MYSQL_TYPE_VARSTR),
      (name: "CONSTRAINT_SCHEMA",           typ: MYSQL_TYPE_VARSTR),
      (name: "CONSTRAINT_NAME",             typ: MYSQL_TYPE_VARSTR),
      (name: "TABLE_CATALOG",               typ: MYSQL_TYPE_VARSTR),
      (name: "TABLE_SCHEMA",                typ: MYSQL_TYPE_VARSTR),
      (name: "TABLE_NAME",                  typ: MYSQL_TYPE_VARSTR),
      (name: "COLUMN_NAME",                 typ: MYSQL_TYPE_VARSTR),
      (name: "ORDINAL_POSITION",            typ: MYSQL_TYPE_VARSTR),
      (name: "POSITION_IN_UNIQUE_CONSTRAINT", typ: MYSQL_TYPE_VARSTR),
      (name: "REFERENCED_TABLE_SCHEMA",     typ: MYSQL_TYPE_VARSTR),
      (name: "REFERENCED_TABLE_NAME",       typ: MYSQL_TYPE_VARSTR),
      (name: "REFERENCED_COLUMN_NAME",      typ: MYSQL_TYPE_VARSTR),
    ]
    var rows: seq[seq[string]]
    for tbl in c.b.tableList():
      for col in c.b.tableInfo(tbl):
        if col.pk > 0:
          rows.add(@["def", c.dbName, "PRIMARY", "def", c.dbName,
                     tbl, col.name, $col.pk, "", "", "", ""])
      for idx in c.b.indexList(tbl):
        if idx.unique:
          for si, cn in c.b.indexColumns(idx.name):
            rows.add(@["def", c.dbName, idx.name, "def", c.dbName,
                       tbl, cn, $(si+1), "", "", "", ""])
      # FK constraints — REFERENCED_TABLE_NAME/COLUMN_NAME populated
      for fk in c.b.foreignKeyList(tbl):
        let cname = "fk_" & tbl & "_" & fk.fromCol
        rows.add(@["def", c.dbName, cname, "def", c.dbName,
                   tbl, fk.fromCol, "1", "1",
                   c.dbName, fk.toTable, fk.toCol])
    await c.sendRS(cols, applyFilters(rows, cols.mapIt(it.name), wf))
    return

  # information_schema.table_constraints
  if "information_schema.table_constraints" in low or "information_schema`.`table_constraints" in low:
    let cols = @[
      (name: "CONSTRAINT_CATALOG", typ: MYSQL_TYPE_VARSTR),
      (name: "CONSTRAINT_SCHEMA",  typ: MYSQL_TYPE_VARSTR),
      (name: "CONSTRAINT_NAME",    typ: MYSQL_TYPE_VARSTR),
      (name: "TABLE_SCHEMA",       typ: MYSQL_TYPE_VARSTR),
      (name: "TABLE_NAME",         typ: MYSQL_TYPE_VARSTR),
      (name: "CONSTRAINT_TYPE",    typ: MYSQL_TYPE_VARSTR),
    ]
    var rows: seq[seq[string]]
    for tbl in c.b.tableList():
      for col in c.b.tableInfo(tbl):
        if col.pk > 0:
          rows.add(@["def", c.dbName, "PRIMARY", c.dbName, tbl, "PRIMARY KEY"])
          break
      for idx in c.b.indexList(tbl):
        if idx.unique:
          rows.add(@["def", c.dbName, idx.name, c.dbName, tbl, "UNIQUE"])
      for fk in c.b.foreignKeyList(tbl):
        let cname = "fk_" & tbl & "_" & fk.fromCol
        rows.add(@["def", c.dbName, cname, c.dbName, tbl, "FOREIGN KEY"])
    await c.sendRS(cols, applyFilters(rows, cols.mapIt(it.name), wf))
    return

  # information_schema.referential_constraints
  if "information_schema.referential_constraints" in low:
    let cols = @[
      (name: "CONSTRAINT_CATALOG",        typ: MYSQL_TYPE_VARSTR),
      (name: "CONSTRAINT_SCHEMA",         typ: MYSQL_TYPE_VARSTR),
      (name: "CONSTRAINT_NAME",           typ: MYSQL_TYPE_VARSTR),
      (name: "UNIQUE_CONSTRAINT_CATALOG", typ: MYSQL_TYPE_VARSTR),
      (name: "UNIQUE_CONSTRAINT_SCHEMA",  typ: MYSQL_TYPE_VARSTR),
      (name: "UNIQUE_CONSTRAINT_NAME",    typ: MYSQL_TYPE_VARSTR),
      (name: "MATCH_OPTION",              typ: MYSQL_TYPE_VARSTR),
      (name: "UPDATE_RULE",               typ: MYSQL_TYPE_VARSTR),
      (name: "DELETE_RULE",               typ: MYSQL_TYPE_VARSTR),
      (name: "TABLE_NAME",                typ: MYSQL_TYPE_VARSTR),
      (name: "REFERENCED_TABLE_NAME",     typ: MYSQL_TYPE_VARSTR),
    ]
    var rows: seq[seq[string]]
    for tbl in c.b.tableList():
      for fk in c.b.foreignKeyList(tbl):
        let cname = "fk_" & tbl & "_" & fk.fromCol
        rows.add(@["def", c.dbName, cname, "def", c.dbName, "PRIMARY",
                   "NONE", fk.onUpdate, fk.onDelete, tbl, fk.toTable])
    await c.sendRS(cols, applyFilters(rows, cols.mapIt(it.name), wf))
    return

  # information_schema.triggers
  if "information_schema.triggers" in low or "information_schema`.`triggers" in low:
    let cols = @[
      (name: "TRIGGER_CATALOG",          typ: MYSQL_TYPE_VARSTR),
      (name: "TRIGGER_SCHEMA",           typ: MYSQL_TYPE_VARSTR),
      (name: "TRIGGER_NAME",             typ: MYSQL_TYPE_VARSTR),
      (name: "EVENT_MANIPULATION",       typ: MYSQL_TYPE_VARSTR),
      (name: "EVENT_OBJECT_CATALOG",     typ: MYSQL_TYPE_VARSTR),
      (name: "EVENT_OBJECT_SCHEMA",      typ: MYSQL_TYPE_VARSTR),
      (name: "EVENT_OBJECT_TABLE",       typ: MYSQL_TYPE_VARSTR),
      (name: "ACTION_ORDER",             typ: MYSQL_TYPE_VARSTR),
      (name: "ACTION_CONDITION",         typ: MYSQL_TYPE_VARSTR),
      (name: "ACTION_STATEMENT",         typ: MYSQL_TYPE_VARSTR),
      (name: "ACTION_ORIENTATION",       typ: MYSQL_TYPE_VARSTR),
      (name: "ACTION_TIMING",            typ: MYSQL_TYPE_VARSTR),
      (name: "DEFINER",                  typ: MYSQL_TYPE_VARSTR),
      (name: "CHARACTER_SET_CLIENT",     typ: MYSQL_TYPE_VARSTR),
      (name: "COLLATION_CONNECTION",     typ: MYSQL_TYPE_VARSTR),
      (name: "DATABASE_COLLATION",       typ: MYSQL_TYPE_VARSTR),
    ]
    var rows: seq[seq[string]]
    try:
      let r = c.b.query("SELECT name, sql FROM sqlite_master WHERE type='trigger'")
      for row in r.rows:
        let tname = row[0]; let tsql = row[1]
        let tl     = tsql.toLowerAscii()
        let timing = if "before" in tl: "BEFORE" else: "AFTER"
        let event  = if "insert" in tl: "INSERT" elif "update" in tl: "UPDATE" else: "DELETE"
        var tbl = ""
        let onIdx = tl.find(" on ")
        if onIdx >= 0:
          let rest = tsql[onIdx+4 .. ^1].strip().splitWhitespace()
          if rest.len > 0: tbl = rest[0].strip(chars={'`','"','\''})
        rows.add(@["def", "mysqlite", tname, event, "def", "mysqlite", tbl,
                   "1", "", tsql, "ROW", timing, "root@localhost",
                   "utf8mb4", "utf8mb4_unicode_ci", "utf8mb4_unicode_ci"])
    except: discard
    await c.sendRS(cols, applyFilters(rows, cols.mapIt(it.name), wf))
    return

  # information_schema.schemata
  if "information_schema.schemata" in low or "information_schema`.`schemata" in low:
    let cols = @[
      (name: "CATALOG_NAME",               typ: MYSQL_TYPE_VARSTR),
      (name: "SCHEMA_NAME",                typ: MYSQL_TYPE_VARSTR),
      (name: "DEFAULT_CHARACTER_SET_NAME", typ: MYSQL_TYPE_VARSTR),
      (name: "DEFAULT_COLLATION_NAME",     typ: MYSQL_TYPE_VARSTR),
      (name: "SQL_PATH",                   typ: MYSQL_TYPE_VARSTR),
    ]
    await c.sendRS(cols, @[@["def", c.dbName, "utf8mb4", "utf8mb4_unicode_ci", ""]])
    return

  # information_schema.views
  if "information_schema.views" in low or "information_schema`.`views" in low:
    let cols = @[
      (name: "TABLE_CATALOG",        typ: MYSQL_TYPE_VARSTR),
      (name: "TABLE_SCHEMA",         typ: MYSQL_TYPE_VARSTR),
      (name: "TABLE_NAME",           typ: MYSQL_TYPE_VARSTR),
      (name: "VIEW_DEFINITION",      typ: MYSQL_TYPE_VARSTR),
      (name: "CHECK_OPTION",         typ: MYSQL_TYPE_VARSTR),
      (name: "IS_UPDATABLE",         typ: MYSQL_TYPE_VARSTR),
      (name: "DEFINER",              typ: MYSQL_TYPE_VARSTR),
      (name: "SECURITY_TYPE",        typ: MYSQL_TYPE_VARSTR),
      (name: "CHARACTER_SET_CLIENT", typ: MYSQL_TYPE_VARSTR),
      (name: "COLLATION_CONNECTION", typ: MYSQL_TYPE_VARSTR),
    ]
    var rows: seq[seq[string]]
    for item in c.b.tableListFull():
      if item.ttype == "VIEW":
        rows.add(@["def", c.dbName, item.name,
                   c.b.tableSchema(item.name), "NONE", "YES",
                   "root@localhost", "DEFINER", "utf8mb4", "utf8mb4_unicode_ci"])
    await c.sendRS(cols, applyFilters(rows, cols.mapIt(it.name), wf))
    return

  # information_schema.routines
  if "information_schema.routines" in low or "information_schema`.`routines" in low:
    let cols = @[
      (name: "SPECIFIC_NAME",        typ: MYSQL_TYPE_VARSTR),
      (name: "ROUTINE_CATALOG",      typ: MYSQL_TYPE_VARSTR),
      (name: "ROUTINE_SCHEMA",       typ: MYSQL_TYPE_VARSTR),
      (name: "ROUTINE_NAME",         typ: MYSQL_TYPE_VARSTR),
      (name: "ROUTINE_TYPE",         typ: MYSQL_TYPE_VARSTR),
      (name: "DATA_TYPE",            typ: MYSQL_TYPE_VARSTR),
      (name: "ROUTINE_DEFINITION",   typ: MYSQL_TYPE_VARSTR),
      (name: "IS_DETERMINISTIC",     typ: MYSQL_TYPE_VARSTR),
      (name: "SQL_DATA_ACCESS",      typ: MYSQL_TYPE_VARSTR),
      (name: "SECURITY_TYPE",        typ: MYSQL_TYPE_VARSTR),
      (name: "DEFINER",              typ: MYSQL_TYPE_VARSTR),
      (name: "CHARACTER_SET_CLIENT", typ: MYSQL_TYPE_VARSTR),
      (name: "COLLATION_CONNECTION", typ: MYSQL_TYPE_VARSTR),
      (name: "DATABASE_COLLATION",   typ: MYSQL_TYPE_VARSTR),
    ]
    var rows: seq[seq[string]]
    for p in c.b.listProcs():
      rows.add(@[p.name, "def", c.dbName, p.name, "PROCEDURE", "",
                 "", "NO", "CONTAINS SQL", "DEFINER", "root@localhost",
                 "utf8mb4", "utf8mb4_unicode_ci", "utf8mb4_unicode_ci"])
    await c.sendRS(cols, applyFilters(rows, cols.mapIt(it.name), wf))
    return

  # Fallback — empty result
  await c.sendRS(@[
    (name: "CONSTRAINT_NAME", typ: MYSQL_TYPE_VARSTR),
    (name: "TABLE_NAME",      typ: MYSQL_TYPE_VARSTR),
    (name: "COLUMN_NAME",     typ: MYSQL_TYPE_VARSTR),
  ], @[])

# ---------------------------------------------------------------------------
# ALTER TABLE MODIFY/CHANGE COLUMN — table reconstruction
# ---------------------------------------------------------------------------

proc handleAlterModify(c: Conn, sql: string) {.async.} =
  ## Reconstruct table to apply MODIFY/CHANGE COLUMN (SQLite limitation workaround).
  let low = sql.toLowerAscii()
  let toks = sql.splitWhitespace()
  if toks.len < 3: await c.sendErr("Invalid ALTER TABLE"); return
  let tname = toks[2].strip(chars = {'`','"','\''})

  # Get current schema
  let schema = c.b.tableSchema(tname)
  if schema.len == 0: await c.sendErr("Table '" & tname & "' not found"); return

  # Parse operation: MODIFY [COLUMN] colname newdef  /  CHANGE [COLUMN] oldname newname newdef
  var colName   = ""   # column to modify/old name
  var newColDef = ""   # new column definition (including new name if CHANGE)

  if " modify " in low:
    let modIdx = low.find(" modify ")
    var rest = sql[modIdx + 8 .. ^1].strip()
    # Skip optional COLUMN keyword
    if rest.toLowerAscii().startsWith("column "):
      rest = rest[7 .. ^1].strip()
    colName   = rest.splitWhitespace()[0].strip(chars = {'`','"','\''})
    newColDef = rest
  elif " change " in low:
    let chgIdx = low.find(" change ")
    var rest = sql[chgIdx + 8 .. ^1].strip()
    if rest.toLowerAscii().startsWith("column "):
      rest = rest[7 .. ^1].strip()
    # old_name new_name new_def
    let parts = rest.splitWhitespace()
    if parts.len < 2: await c.sendErr("Invalid CHANGE COLUMN"); return
    colName   = parts[0].strip(chars = {'`','"','\''})
    newColDef = rest[parts[0].len .. ^1].strip()

  if colName.len == 0: await c.sendErr("Could not parse column name"); return

  # Rebuild schema: find old column definition and replace it
  let parenOpen  = schema.find('(')
  let parenClose = schema.rfind(')')
  if parenOpen < 0 or parenClose < 0:
    await c.sendErr("Cannot parse schema for " & tname); return

  let tableDecl = schema[0 ..< parenOpen + 1]
  let inner     = schema[parenOpen + 1 ..< parenClose]
  var newCols: seq[string]
  var found = false
  for col in splitColDefs(inner):
    let firstTok = col.strip().splitWhitespace()
    if firstTok.len > 0 and
       firstTok[0].strip(chars = {'`','"','\''}).toLowerAscii() == colName.toLowerAscii():
      newCols.add(newColDef)
      found = true
    else:
      newCols.add(col)

  if not found: await c.sendErr("Column '" & colName & "' not found"); return

  let newSchema = tableDecl & "\n  " & newCols.join(",\n  ") & "\n)"
  let tmpName   = "_tmp_" & tname

  try:
    c.b.db.exec(db_sqlite.sql("DROP TABLE IF EXISTS `" & tmpName & "`"))
    c.b.db.exec(db_sqlite.sql(newSchema.replace(tname, tmpName)))
    # Copy data (columns that exist in both)
    let oldCols = c.b.tableInfo(tname).mapIt(it.name)
    let copyList = oldCols.join(", ")
    c.b.db.exec(db_sqlite.sql("INSERT INTO `" & tmpName & "` (" & copyList &
                               ") SELECT " & copyList & " FROM `" & tname & "`"))
    c.b.db.exec(db_sqlite.sql("DROP TABLE `" & tname & "`"))
    c.b.db.exec(db_sqlite.sql("ALTER TABLE `" & tmpName & "` RENAME TO `" & tname & "`"))
    await c.sendOK()
  except DbError as e:
    try: c.b.db.exec(db_sqlite.sql("DROP TABLE IF EXISTS `" & tmpName & "`"))
    except: discard
    await c.sendMysqlErr(mapSqliteError(e.msg))

# ---------------------------------------------------------------------------
# Stored procedure handlers
# ---------------------------------------------------------------------------

proc handleCreateProc(c: Conn, sql: string) {.async.} =
  try:
    let (name, params, body) = procs.parseCreateProc(sql)
    c.b.saveProc(name, params, body)
    info fmt"[{c.id}] Created procedure: {name}"
    await c.sendOK()
  except Exception as e:
    await c.sendErr(e.msg)

proc handleDropProc(c: Conn, sql: string) {.async.} =
  let low = sql.toLowerAscii()
  let ifExists = "if exists" in low
  # Extract proc name (last token before any parenthesis)
  let clean = sql.replace("IF EXISTS", "").replace("if exists", "")
                 .replace("DROP PROCEDURE", "").replace("drop procedure", "").strip()
  let name = clean.splitWhitespace()[0].strip(chars = {'`', '"', '\''})
  try:
    c.b.dropProc(name, ifExists)
    await c.sendOK()
  except Exception as e:
    if ifExists: await c.sendOK()
    else: await c.sendErr(e.msg)

proc handleCallProc(c: Conn, sql: string) {.async.} =
  try:
    let (name, args) = procs.parseCall(sql)
    let results = procs.callProc(c.b, name, args)
    # Return the last result set (or first SELECT result)
    var sent = false
    for r in results:
      if r.isQuery and r.cols.len > 0:
        let cols = r.cols.mapIt((name: it.name, typ: MYSQL_TYPE_VARSTR))
        await c.sendRS(cols, r.rows)
        sent = true
        break
    if not sent:
      await c.sendOK()
  except Exception as e:
    await c.sendErr(e.msg)

proc handleShowProcedures(c: Conn) {.async.} =
  let prlist = c.b.listProcs()
  let cols = @[
    (name: "Db",               typ: MYSQL_TYPE_VARSTR),
    (name: "Name",             typ: MYSQL_TYPE_VARSTR),
    (name: "Type",             typ: MYSQL_TYPE_VARSTR),
    (name: "Definer",          typ: MYSQL_TYPE_VARSTR),
    (name: "Modified",         typ: MYSQL_TYPE_VARSTR),
    (name: "Created",          typ: MYSQL_TYPE_VARSTR),
    (name: "Security_type",    typ: MYSQL_TYPE_VARSTR),
    (name: "Comment",          typ: MYSQL_TYPE_VARSTR),
    (name: "character_set_client", typ: MYSQL_TYPE_VARSTR),
    (name: "collation_connection", typ: MYSQL_TYPE_VARSTR),
    (name: "Database Collation",   typ: MYSQL_TYPE_VARSTR),
  ]
  var rows: seq[seq[string]]
  for p in prlist:
    rows.add(@["mysqlite", p.name, "PROCEDURE", "root@localhost",
               "", "", "DEFINER", "", "utf8mb4", "utf8mb4_unicode_ci", "utf8mb4_unicode_ci"])
  await c.sendRS(cols, rows)

proc handleSQL(c: Conn, sqlStr: string, extraSqls: seq[string] = @[]) {.async.}

# ---------------------------------------------------------------------------
# PERFORMANCE_SCHEMA stub — return empty result for any query against it
# ---------------------------------------------------------------------------

proc handlePerfSchema(c: Conn) {.async.} =
  await c.sendRS(@[
    (name: "SCHEMA_NAME", typ: MYSQL_TYPE_VARSTR),
  ], @[])

# ---------------------------------------------------------------------------
# Text-form prepared statements: PREPARE / EXECUTE / DEALLOCATE
# ---------------------------------------------------------------------------

proc handlePrepareText(c: Conn, name, stmtSql: string) {.async.} =
  let q = translate(stmtSql)
  let xlSql = if q.kind == qkSQL: q.sql else: stmtSql
  c.textStmts[name.toLowerAscii()] = xlSql
  info fmt"[{c.id}] PREPARE {name}: {xlSql}"
  await c.sendOK()

proc handleExecuteText(c: Conn, name, usingPart: string) {.async.} =
  let key = name.toLowerAscii()
  if key notin c.textStmts:
    await c.sendErr("Unknown prepared statement '" & name & "'"); return
  var stmtSql = c.textStmts[key]
  # Bind @vars from USING clause
  if usingPart.len > 0:
    var paramVals: seq[string]
    for vname in usingPart.split(','):
      let vk = vname.strip().toLowerAscii()
      paramVals.add(c.userVars.getOrDefault(vk, "NULL"))
    # Substitute ? placeholders
    var r = ""
    var pi = 0
    for ch in stmtSql:
      if ch == '?' and pi < paramVals.len:
        r.add("'" & paramVals[pi].replace("'", "''") & "'"); inc pi
      else:
        r.add(ch)
    stmtSql = r
  await c.handleSQL(stmtSql)

proc handleDeallocateText(c: Conn, name: string) {.async.} =
  c.textStmts.del(name.toLowerAscii())
  await c.sendOK()

# ---------------------------------------------------------------------------
# SET command handler — track autocommit state
# ---------------------------------------------------------------------------

proc handleSet(c: Conn, sql: string) {.async.} =
  let low = sql.toLowerAscii()
  # SET FOREIGN_KEY_CHECKS = 0/1 — toggle SQLite foreign key enforcement
  if "foreign_key_checks" in low:
    let val = low.replace("set", "").replace("foreign_key_checks", "")
                 .replace("=", "").replace(";", "").strip()
    let on = val notin ["0", "false", "off"]
    try: c.b.db.exec(db_sqlite.sql(if on: "PRAGMA foreign_keys = ON"
                                   else: "PRAGMA foreign_keys = OFF"))
    except: discard
  # SET autocommit = 0/1
  if "autocommit" in low:
    let val = low.replace("set", "").replace("autocommit", "")
                 .replace("=", "").replace(";", "").strip()
    if val in ["0", "false", "off"]:
      c.autocommit = false
      await c.beginTx()
    else:
      if c.inTransaction:
        await c.commitTx()
      c.autocommit = true
  # Capture @user_variable = value  (SET @name = expr, ...)
  # Split on comma, process each assignment
  let body = sql[sql.toLowerAscii().find("set") + 3 .. ^1].strip()
  for part in body.split(','):
    let p = part.strip()
    let eqAt = p.find('=')
    if eqAt < 0: continue
    let lhs = p[0 ..< eqAt].strip()
    if lhs.startsWith("@") or lhs.startsWith("`@"):
      let varName = lhs.strip(chars = {'`', ' '}).toLowerAscii()
      var rhs = p[eqAt + 1 .. ^1].strip().strip(chars = {';'})
      # Evaluate simple literals; strip quotes
      if rhs.len >= 2 and rhs[0] in {'\'', '"'} and rhs[^1] == rhs[0]:
        rhs = rhs[1 ..< rhs.len - 1]
      c.userVars[varName] = rhs
  await c.sendOK()

# ---------------------------------------------------------------------------
# Generic SQL execution with proper error mapping
# ---------------------------------------------------------------------------

proc translateMatchAgainst(c: Conn, sql: string): string =
  ## MATCH(col1,col2) AGAINST ('term' ...) → FTS5 or LIKE fallback.
  result = sql
  var iterations = 0
  while iterations < 10:
    inc iterations
    let low = result.toLowerAscii()
    let matchAt = low.find("match(")
    if matchAt < 0 or (matchAt > 0 and result[matchAt-1] in {'a'..'z','A'..'Z','0'..'9','_'}):
      break
    # Extract cols between MATCH( ... )
    var depth = 1; var j = matchAt + 6
    while j < result.len and depth > 0:
      if result[j] == '(': inc depth
      elif result[j] == ')': dec depth
      inc j
    let matchEnd = j   # position after closing ')'
    let cols = result[matchAt+6 ..< matchEnd-1].split(',')
    # Find AGAINST (
    let againstAt = low.find("against", matchEnd)
    if againstAt < 0: break
    let aParenAt = result.find('(', againstAt)
    if aParenAt < 0: break
    depth = 1; j = aParenAt + 1
    while j < result.len and depth > 0:
      if result[j] == '(': inc depth
      elif result[j] == ')': dec depth
      inc j
    let againstEnd = j
    var term = result[aParenAt+1 ..< againstEnd-1].strip()
    for mode in [" in boolean mode", " in natural language mode", " with query expansion"]:
      if term.toLowerAscii().endsWith(mode):
        term = term[0 ..< term.len - mode.len].strip(); break
    # Try FTS5 table first, fall back to LIKE
    let fromAt = low.find(" from ", 0)
    var tname = ""
    if fromAt >= 0:
      tname = result[fromAt+6 .. ^1].strip().splitWhitespace()[0]
                                    .strip(chars = {'`','"','\''})
    let ftsTable = tname & "_fts"
    var replacement: string
    try:
      let check = c.b.query("SELECT 1 FROM sqlite_master WHERE type='table' AND name='" & ftsTable & "' LIMIT 1")
      if check.rows.len > 0:
        replacement = "rowid IN (SELECT rowid FROM " & ftsTable & " WHERE " &
                      ftsTable & " MATCH " & term & ")"
      else: raise newException(ValueError, "no fts")
    except:
      # LIKE fallback
      let bare = term.strip(chars = {'\'', '"'})
      let likes = cols.mapIt(it.strip().strip(chars={'`','"','\''}) &
                             " LIKE '%" & bare & "%'")
      replacement = "(" & likes.join(" OR ") & ")"
    result = result[0 ..< matchAt] & replacement & result[againstEnd .. ^1]

proc execSql(c: Conn, sqlStr: string) {.async.} =
  ## Execute one SQL string, send result or OK/ERR.
  var s = sqlStr

  # Replace FOUND_ROWS() with the stored count (case-insensitive)
  if "found_rows" in s.toLowerAscii():
    s = s.replace("FOUND_ROWS()", $c.foundRows)
    s = s.replace("found_rows()", $c.foundRows)
    s = s.replace("Found_Rows()", $c.foundRows)

  # Replace ROW_COUNT() with last DML affected rows
  if "row_count" in s.toLowerAscii():
    s = s.replace("ROW_COUNT()", $c.affectedRows)
    s = s.replace("row_count()", $c.affectedRows)
    s = s.replace("Row_Count()", $c.affectedRows)

  # Replace LAST_INSERT_ID() with tracked value
  if "last_insert_id" in s.toLowerAscii():
    s = s.replace("LAST_INSERT_ID()", $c.lastInsertId)
    s = s.replace("last_insert_id()", $c.lastInsertId)

  # Replace CONNECTION_ID() with connection counter
  if "connection_id" in s.toLowerAscii():
    s = s.replace("CONNECTION_ID()", $c.id)
    s = s.replace("connection_id()", $c.id)

  # Replace DATABASE() / SCHEMA() with current db name
  if "database()" in s.toLowerAscii() or "schema()" in s.toLowerAscii():
    let dbQ = "'" & c.dbName.replace("'", "''") & "'"
    s = s.replace("DATABASE()", dbQ)
    s = s.replace("database()", dbQ)
    s = s.replace("SCHEMA()", dbQ)
    s = s.replace("schema()", dbQ)

  # SQL_CALC_FOUND_ROWS — detect before stripping, then strip before SQLite sees it
  let hadCalcRows = "sql_calc_found_rows" in s.toLowerAscii()
  if hadCalcRows:
    s = s.replace("SQL_CALC_FOUND_ROWS ", "")
    s = s.replace("sql_calc_found_rows ", "")
    s = s.replace("SQL_CALC_FOUND_ROWS\t", "")
    s = s.replace("sql_calc_found_rows\t", "")

  # Handle SELECT ... INTO @var (store result in user variable)
  block selectIntoVar:
    let sl = s.toLowerAscii()
    if sl.startsWith("select") and " into " in sl:
      let intoIdx = sl.find(" into ")
      let afterInto = s[intoIdx + 6 .. ^1].strip()
      # Must be @varname (not OUTFILE/DUMPFILE — those already stripped)
      if afterInto.startsWith("@"):
        let varName = afterInto.splitWhitespace()[0]
                                .strip(chars = {',', ';'}).toLowerAscii()
        # Remove the INTO @var from the SQL and execute
        let cleanSql = s[0 ..< intoIdx].strip()
        try:
          let r = c.b.run(cleanSql)
          if r.isQuery and r.rows.len > 0 and r.rows[0].len > 0:
            c.userVars[varName] = r.rows[0][0]
          await c.sendOK()
        except DbError as e:
          await c.sendMysqlErr(mapSqliteError(e.msg))
        except Exception as e:
          await c.sendErr(e.msg)
        return

  if not c.autocommit and not c.inTransaction:
    let low = s.toLowerAscii()
    if low.startsWith("insert") or low.startsWith("update") or
       low.startsWith("delete") or low.startsWith("replace"):
      c.autoBegin()
  try:
    let r = c.b.run(s)
    if r.isQuery:
      if hadCalcRows: c.foundRows = int64(r.rows.len)
      let cols = r.cols.mapIt((name: it.name, typ: MYSQL_TYPE_VARSTR))
      await c.sendRS(cols, r.rows)
    else:
      c.affectedRows = r.affected
      if r.lastId > 0: c.lastInsertId = r.lastId
      await c.sendOK(r.affected, r.lastId)
  except DbError as e:
    warn fmt"[{c.id}] SQL error: {e.msg}"
    # Swallow errors from DDL that SQLite doesn't support (e.g. MySQL-specific
    # CREATE/ALTER/DROP syntax). Real data errors (DML) are still surfaced.
    let low = s.toLowerAscii()
    let isDDL = low.startsWith("create") or low.startsWith("alter") or
                low.startsWith("drop")   or low.startsWith("rename") or
                low.startsWith("grant")  or low.startsWith("revoke") or
                low.startsWith("set ")   or low.startsWith("optimize") or
                low.startsWith("analyze") or low.startsWith("repair") or
                low.startsWith("flush")  or low.startsWith("lock ")  or
                low.startsWith("unlock")
    if isDDL:
      await c.sendOK()
    else:
      await c.sendMysqlErr(mapSqliteError(e.msg))
  except Exception as e:
    warn fmt"[{c.id}] Error: {e.msg}"
    await c.sendErr(e.msg)

proc handleSQL(c: Conn, sqlStr: string, extraSqls: seq[string] = @[]) {.async.} =
  # Translate MATCH AGAINST if present
  let finalSql = if "match(" in sqlStr.toLowerAscii(): translateMatchAgainst(c, sqlStr)
                 else: sqlStr
  await c.execSql(finalSql)
  # Run extra statements (FTS table creation, sync triggers, etc.)
  for extra in extraSqls:
    try: discard c.b.run(extra)
    except: discard   # best-effort; don't fail the main command

# ---------------------------------------------------------------------------
# Prepared statements: COM_STMT_PREPARE (0x16)
# ---------------------------------------------------------------------------

proc handleStmtPrepare(c: Conn, sql: string) {.async.} =
  ## Parse a prepared statement, register it, and return the prepared stmt response.
  let q = translate(sql)
  let translatedSql = if q.kind == qkSQL: q.sql else: sql

  # Count ? placeholders
  var numParams = 0
  for ch in translatedSql:
    if ch == '?': inc numParams

  inc c.nextStmtId
  let stmtId = c.nextStmtId
  c.stmts[stmtId] = PreparedStmt(id: stmtId, sql: translatedSql, numParams: numParams)

  # COM_STMT_PREPARE response:
  # OK: 0x00 + stmt_id(4) + num_columns(2) + num_params(2) + reserved(1) + warning_count(2)
  var pkt = "\x00"
  pkt.add(le32(int(stmtId)))
  pkt.add(le16(0))           # num_columns (simplified: 0, client will discover)
  pkt.add(le16(numParams))
  pkt.add("\x00")            # reserved
  pkt.add(le16(0))           # warning count
  await c.send(pkt)
  inc c.sq  # skip

  # Send param definitions if any
  if numParams > 0:
    for _ in 0 ..< numParams:
      await c.send(buildColumnDef("?", typ = MYSQL_TYPE_VARSTR))
    await c.send(buildEOF())

# ---------------------------------------------------------------------------
# Prepared statements: COM_STMT_EXECUTE (0x17) — full binary param binding
# ---------------------------------------------------------------------------

proc readBinaryDate(data: string, pos: var int): string =
  ## Parse MySQL binary DATE/DATETIME/TIMESTAMP value.
  if pos >= data.len: return ""
  let length = int(uint8(data[pos])); inc pos
  if length == 0: return "0000-00-00 00:00:00"
  if pos + length > data.len: return ""
  let year  = int(uint8(data[pos])) or (int(uint8(data[pos+1])) shl 8)
  let month = int(uint8(data[pos+2]))
  let day   = int(uint8(data[pos+3]))
  var s = $year & "-" & (if month < 10: "0" else: "") & $month &
          "-" & (if day   < 10: "0" else: "") & $day
  if length >= 7:
    let hr  = int(uint8(data[pos+4]))
    let mn  = int(uint8(data[pos+5]))
    let sc  = int(uint8(data[pos+6]))
    s.add(" " & (if hr < 10: "0" else: "") & $hr & ":" &
                 (if mn < 10: "0" else: "") & $mn & ":" &
                 (if sc < 10: "0" else: "") & $sc)
  inc pos, length
  result = s

proc parseBinaryParams(data: string, stmt: var PreparedStmt): seq[string] =
  ## Parse COM_STMT_EXECUTE binary payload, return SQL-ready param strings.
  ## data[0] = cmd byte (0x17), data[1..4] = stmt_id, [5] = flags, [6..9] = iter
  let numParams = stmt.numParams
  if numParams == 0: return @[]

  var pos = 10   # skip cmd(1) + stmt_id(4) + flags(1) + iter-count(4)
  if pos >= data.len: return @[]

  # null-bitmap: ceil(numParams / 8) bytes
  let bitmapLen = (numParams + 7) div 8
  if pos + bitmapLen > data.len: return @[]
  var isNull: seq[bool]
  for i in 0 ..< numParams:
    isNull.add((uint8(data[pos + i div 8]) and (1u8 shl (i mod 8))) != 0)
  inc pos, bitmapLen

  # new_params_bound_flag
  if pos >= data.len: return @[]
  let newBound = uint8(data[pos]) == 1
  inc pos

  if newBound:
    stmt.paramTypes.setLen(0)
    for _ in 0 ..< numParams:
      if pos + 1 >= data.len:
        stmt.paramTypes.add(0xFDu8); inc pos, 2; continue
      stmt.paramTypes.add(uint8(data[pos]))   # type code
      inc pos, 2                               # skip unsigned-flag byte

  # Ensure we have types (may reuse from previous bound call)
  while stmt.paramTypes.len < numParams:
    stmt.paramTypes.add(0xFDu8)   # default: string

  # Decode each value
  for i in 0 ..< numParams:
    if isNull[i]: result.add("NULL"); continue
    let t = stmt.paramTypes[i]
    case t
    of 0x01u8:  # TINY — 1 byte signed
      if pos >= data.len: result.add("0"); continue
      result.add($int8(data[pos])); inc pos
    of 0x02u8, 0x0Du8:  # SHORT / YEAR — 2 bytes LE
      if pos + 1 >= data.len: result.add("0"); inc pos, 2; continue
      let v = int(uint8(data[pos])) or (int(uint8(data[pos+1])) shl 8)
      result.add($int16(v)); inc pos, 2
    of 0x03u8, 0x09u8:  # LONG / INT24 — 4 bytes LE
      if pos + 3 >= data.len: result.add("0"); inc pos, 4; continue
      var v = int32(uint8(data[pos])) or (int32(uint8(data[pos+1])) shl 8) or
              (int32(uint8(data[pos+2])) shl 16) or (int32(uint8(data[pos+3])) shl 24)
      result.add($v); inc pos, 4
    of 0x08u8:  # LONGLONG — 8 bytes LE
      if pos + 7 >= data.len: result.add("0"); inc pos, 8; continue
      var v: int64 = 0
      for b in 0 ..< 8: v = v or (int64(uint8(data[pos+b])) shl (b*8))
      result.add($v); inc pos, 8
    of 0x04u8:  # FLOAT — 4 bytes IEEE 754
      if pos + 3 >= data.len: result.add("0"); inc pos, 4; continue
      var bytes: array[4, byte]
      for b in 0..3: bytes[b] = uint8(data[pos+b])
      var f: float32; copyMem(addr f, addr bytes[0], 4)
      result.add($f); inc pos, 4
    of 0x05u8:  # DOUBLE — 8 bytes IEEE 754
      if pos + 7 >= data.len: result.add("0"); inc pos, 8; continue
      var bytes: array[8, byte]
      for b in 0..7: bytes[b] = uint8(data[pos+b])
      var d: float64; copyMem(addr d, addr bytes[0], 8)
      result.add($d); inc pos, 8
    of 0x07u8, 0x0Au8, 0x0Bu8, 0x0Cu8:  # TIMESTAMP / DATE / TIME / DATETIME
      let s = readBinaryDate(data, pos)
      result.add("'" & s & "'")
    else:
      # String / blob / decimal / everything else → length-encoded string
      let s = readLenEncStr(data, pos)
      result.add("'" & s.replace("'", "''") & "'")

proc substituteParams(sql: string, params: seq[string]): string =
  ## Replace ? placeholders with bound param values.
  var r = ""
  var pi = 0
  for ch in sql:
    if ch == '?' and pi < params.len:
      r.add(params[pi]); inc pi
    else:
      r.add(ch)
  result = r

proc handleStmtExecute(c: Conn, data: string) {.async.} =
  if data.len < 5:
    await c.sendErr("Malformed COM_STMT_EXECUTE"); return

  let stmtId = uint32(uint8(data[1])) or (uint32(uint8(data[2])) shl 8) or
               (uint32(uint8(data[3])) shl 16) or (uint32(uint8(data[4])) shl 24)

  if stmtId notin c.stmts:
    await c.sendErr("Unknown prepared statement id " & $stmtId); return

  var stmt = c.stmts[stmtId]
  let finalSql =
    if stmt.numParams > 0:
      let params = parseBinaryParams(data, stmt)
      c.stmts[stmtId] = stmt   # persist updated paramTypes
      if params.len > 0:
        substituteParams(stmt.sql, params)
      else:
        stmt.sql
    else:
      stmt.sql
  await c.handleSQL(finalSql)

# ---------------------------------------------------------------------------
# Multi-statement splitting (respects quoted strings and backtick identifiers)
# ---------------------------------------------------------------------------

proc handleFieldList(c: Conn, payload: string) {.async.} =
  ## COM_FIELD_LIST (0x04): payload = table\0[wildcard]
  let nullAt = payload.find('\x00')
  let table  = if nullAt >= 0: payload[0 ..< nullAt] else: payload
  let tname  = table.strip(chars = {'`', '"', '\''})
  let info   = c.b.tableInfo(tname)
  for col in info:
    let flags: uint16 = if col.pk > 0: 0x0003u16 else: 0x0000u16
    var def = buildColumnDef(col.name, tname, MYSQL_TYPE_VARSTR, flags)
    # Append default value as lenenc string (required by protocol)
    def.add(lenEncStr(col.dflt))
    await c.send(def)
  await c.send(buildEOF())

proc splitStatements(sql: string): seq[string] =
  var cur = ""
  var inSingle  = false
  var inDouble  = false
  var inBacktick = false
  var i = 0
  while i < sql.len:
    let ch = sql[i]
    if inSingle:
      cur.add(ch)
      if ch == '\'' and (i == 0 or sql[i-1] != '\\'): inSingle = false
    elif inDouble:
      cur.add(ch)
      if ch == '"' and (i == 0 or sql[i-1] != '\\'): inDouble = false
    elif inBacktick:
      cur.add(ch)
      if ch == '`': inBacktick = false
    elif ch == '\'':
      inSingle = true; cur.add(ch)
    elif ch == '"':
      inDouble = true; cur.add(ch)
    elif ch == '`':
      inBacktick = true; cur.add(ch)
    elif ch == ';':
      let t = cur.strip()
      if t.len > 0: result.add(t)
      cur = ""
    else:
      cur.add(ch)
    inc i
  let t = cur.strip()
  if t.len > 0: result.add(t)

# ---------------------------------------------------------------------------
# Main connection handler
# ---------------------------------------------------------------------------

var connCounter {.global.}: uint32 = 0

proc handleConnection*(sock: AsyncSocket, b: Backend, cfg: Config) {.async.} =
  inc connCounter
  let c = Conn(sock: sock, sq: 0, csq: 0, b: b, id: connCounter,
               autocommit: true, inTransaction: false, compressed: false,
               stmts: initTable[uint32, PreparedStmt](), nextStmtId: 0,
               userVars: initTable[string, string](),
               textStmts: initTable[string, string](),
               foundRows: 0, lastInsertId: 0, dbName: "mysqlite")

  inc stats.activeConns
  inc stats.totalConns
  try:
    # 1. Handshake
    await writePacket(sock, c.sq, buildHandshake(c.id)); inc c.sq

    # 2. Client auth (always uncompressed — compression starts after OK)
    let (_, authData) = await readPacket(sock)
    # SSL request: 32-byte packet with CLIENT_SSL set — reject gracefully
    const CLIENT_SSL = 0x00000800u32
    if authData.len == 32:
      let capsCheck = uint32(uint8(authData[0])) or (uint32(uint8(authData[1])) shl 8) or
                      (uint32(uint8(authData[2])) shl 16) or (uint32(uint8(authData[3])) shl 24)
      if (capsCheck and CLIENT_SSL) != 0:
        # SSL upgrade packet: client will now send the real auth — read it
        let (_, realAuthData) = await readPacket(sock)
        let _ = realAuthData   # discard; we don't support SSL so just send ERR
        await writePacket(sock, 2u8,
          buildERR(2026u16, "SSL connection error: SSL is not supported by this server", "08S01"))
        sock.close(); return
    let (caps, user, db) = parseClientAuth(authData)
    if db.len > 0: c.dbName = db
    c.compressed = (caps and CLIENT_COMPRESS) != 0
    info fmt"[{c.id}] Connected: user={user} compress={c.compressed}"
    # Enable case-insensitive LIKE and foreign key enforcement
    try: c.b.db.exec(db_sqlite.sql("PRAGMA case_sensitive_like = OFF"))
    except: discard
    try: c.b.db.exec(db_sqlite.sql("PRAGMA foreign_keys = ON"))
    except: discard
    # Auth OK must be sequence number 2: Handshake(0) → ClientAuth(1) → OK(2)
    c.sq = 2
    await c.sendOK()

    # 3. Command loop — use compressed reads if client negotiated compression
    while not sock.isClosed():
      let (_, pkt) = if c.compressed: await readPacketCompressed(sock)
                     else: await readPacket(sock)
      if pkt.len == 0: break

      c.sq = 1
      let cmd = uint8(pkt[0])

      case cmd
      of 0x01:  # COM_QUIT
        if c.inTransaction: await c.rollbackTx()
        info fmt"[{c.id}] Quit"
        break

      of 0x02:  # COM_INIT_DB
        c.dbName = pkt[1..^1].strip()
        info fmt"[{c.id}] USE {c.dbName}"
        await c.sendOK()

      of 0x04:  # COM_FIELD_LIST
        await c.handleFieldList(pkt[1..^1])

      of 0x07:  # COM_REFRESH
        await c.sendOK()

      of 0x09:  # COM_STATISTICS — return a plain text status line
        let statStr = fmt"Uptime: 0  Threads: 1  Questions: {stats.totalQueries}  " &
                      "Slow queries: 0  Opens: 0  Flush tables: 1  " &
                      "Open tables: 0  Queries per second avg: 0.000"
        await c.send(statStr)

      of 0x0E:  # COM_PING
        await c.sendOK()

      of 0x16:  # COM_STMT_PREPARE
        let sql = pkt[1..^1].strip()
        debug fmt"[{c.id}] PREPARE: {sql}"
        await c.handleStmtPrepare(sql)

      of 0x17:  # COM_STMT_EXECUTE
        debug fmt"[{c.id}] STMT_EXECUTE stmtId={uint32(uint8(pkt[1]))}"
        await c.handleStmtExecute(pkt)

      of 0x19:  # COM_STMT_CLOSE
        if pkt.len >= 5:
          let sid = uint32(uint8(pkt[1])) or (uint32(uint8(pkt[2])) shl 8) or
                    (uint32(uint8(pkt[3])) shl 16) or (uint32(uint8(pkt[4])) shl 24)
          c.stmts.del(sid)
        # No response for COM_STMT_CLOSE

      of 0x1A:  # COM_STMT_RESET
        await c.sendOK()

      of 0x1B:  # COM_SET_OPTION
        await c.sendEOF() # send EOF as acknowledgment (MySQL protocol quirk)

      of 0x03:  # COM_QUERY
        inc stats.totalQueries
        let rawSql = pkt[1..^1].strip()
        debug fmt"[{c.id}] {rawSql}"

        # Multi-statement: execute all but last silently, dispatch last normally
        let stmts = splitStatements(rawSql)
        let dispatchSql = if stmts.len > 0: stmts[^1] else: rawSql
        if stmts.len > 1:
          for i in 0 ..< stmts.len - 1:
            try: discard c.b.run(stmts[i])
            except: discard

        # Handle SAVEPOINT / RELEASE / ROLLBACK TO before translation
        let low = dispatchSql.toLowerAscii()

        if low.startsWith("savepoint"):
          c.b.db.exec(db_sqlite.sql(dispatchSql))
          await c.sendOK()
        elif low.startsWith("release savepoint"):
          c.b.db.exec(db_sqlite.sql(dispatchSql))
          await c.sendOK()
        elif low.startsWith("rollback to"):
          c.b.db.exec(db_sqlite.sql(dispatchSql))
          await c.sendOK()
        elif low.startsWith("begin") or low == "start transaction":
          await c.beginTx()
          await c.sendOK()
        elif low == "commit" or low == "commit work":
          await c.commitTx()
          await c.sendOK()
        elif low == "rollback" or low == "rollback work":
          await c.rollbackTx()
          await c.sendOK()
        elif low.startsWith("set") and "autocommit" in low:
          await c.handleSet(dispatchSql)
        elif "mysql.user" in low or "mysql.db" in low or
             "mysql`.`user" in low or "mysql`.`db" in low:
          await c.handleMysqlSystemTable(dispatchSql)
        elif "information_schema" in low:
          await c.handleInfoSchema(dispatchSql)
        elif "performance_schema" in low:
          await c.handlePerfSchema()
        else:
          let q = translate(dispatchSql)
          case q.kind
          of qkOK:
            await c.sendOK()
          of qkUseDb:
            c.dbName = q.table
            info fmt"[{c.id}] USE {c.dbName}"
            await c.sendOK()
          of qkShowTables:
            await c.handleShowTables(q.param)
          of qkShowColumns:
            await c.handleShowColumns(q.table, q.param == "full")
          of qkShowIndex:
            await c.handleShowIndex(q.table)
          of qkShowVariables:
            await c.handleShowVariables(q.param)
          of qkShowStatus:
            await c.sendRS(@[
              (name: "Variable_name", typ: MYSQL_TYPE_VARSTR),
              (name: "Value",         typ: MYSQL_TYPE_VARSTR),
            ], @[])
          of qkShowDatabases:
            await c.sendRS(@[(name: "Database", typ: MYSQL_TYPE_VARSTR)],
                           @[@["mysqlite"]])
          of qkShowCreateTable:
            await c.handleShowCreateTable(q.table, q.param == "view")
          of qkSelectVars:
            await c.handleSelectVars(q.sql)
          of qkCreateProc:
            await c.handleCreateProc(q.sql)
          of qkDropProc:
            await c.handleDropProc(q.sql)
          of qkCallProc:
            await c.handleCallProc(q.sql)
          of qkShowWarnings:
            await c.sendRS(@[
              (name: "Level",   typ: MYSQL_TYPE_VARSTR),
              (name: "Code",    typ: MYSQL_TYPE_VARSTR),
              (name: "Message", typ: MYSQL_TYPE_VARSTR),
            ], @[])
          of qkShowProcedures:
            await c.handleShowProcedures()
          of qkShowTableStatus:
            await c.handleShowTableStatus(q.param)
          of qkShowCollation:
            await c.handleShowCollation()
          of qkShowCharset:
            await c.handleShowCharset()
          of qkShowEngines:
            await c.handleShowEngines()
          of qkShowGrants:
            await c.handleShowGrants()
          of qkShowTriggers:
            await c.handleShowTriggers()
          of qkShowCreateTrigger:
            await c.handleShowCreateTrigger(q.table)
          of qkShowCreateProc:
            await c.handleShowCreateProc(q.table)
          of qkShowProcesslist:
            await c.handleShowProcesslist()
          of qkAlterModify:
            await c.handleAlterModify(q.sql)
          of qkCreateTableLike:
            let srcSchema = c.b.tableSchema(q.param)
            if srcSchema.len == 0:
              await c.sendErr("Table '" & q.param & "' doesn't exist")
            else:
              let newSchema = srcSchema.replace(q.param, q.table)
              try:
                c.b.db.exec(db_sqlite.sql(newSchema))
                await c.sendOK()
              except DbError as e:
                await c.sendMysqlErr(mapSqliteError(e.msg))
          of qkPrepareStmt:
            await c.handlePrepareText(q.table, q.sql)
          of qkExecuteStmt:
            await c.handleExecuteText(q.table, q.sql)
          of qkDeallocateStmt:
            await c.handleDeallocateText(q.table)
          of qkSQL:
            await c.handleSQL(q.sql, q.extraSql)
      else:
        warn fmt"[{c.id}] Unknown cmd: 0x{cmd:02X}"
        await c.sendOK()

  except IOError:
    discard
  except:
    # Catch Nim Defects (IndexDefect, RangeDefect, etc.) that bypass Exception
    let msg = getCurrentExceptionMsg()
    error fmt"[{c.id}] fatal: {msg}"
  finally:
    dec stats.activeConns
    # Roll back any uncommitted transaction on disconnect
    try:
      if c.inTransaction: c.b.db.exec(sql"ROLLBACK")
    except: discard
    sock.close()
    info fmt"[{c.id}] Disconnected"
