## SQLite backend — wraps db_connector/db_sqlite.
import db_connector/db_sqlite
import db_connector/sqlite3 as sqlite3lib
import std/[strutils]
import ./functions as funcs

type
  Backend* = ref object
    db*:   DbConn
    path*: string

proc open*(path: string): Backend =
  result = Backend(path: path)
  result.db = db_sqlite.open(path, "", "", "")
  # Enable WAL for better ACID durability
  result.db.exec(sql"PRAGMA journal_mode=WAL")
  result.db.exec(sql"PRAGMA foreign_keys=ON")
  result.db.exec(sql"PRAGMA synchronous=FULL")  # ACID durability
  # Register MySQL-compatible functions
  funcs.registerAll(result.db)

proc close*(b: Backend) =
  db_sqlite.close(b.db)

type
  ColInfo* = object
    name*: string
    typ*:  string

  QueryResult* = object
    cols*:     seq[ColInfo]
    rows*:     seq[seq[string]]
    affected*: int64
    lastId*:   int64
    isQuery*:  bool   ## true = result set, false = DML

proc rawErrMsg(db: DbConn): string =
  $sqlite3lib.errmsg(db)

proc exec*(b: Backend, sql: string): QueryResult =
  ## Execute a DML/DDL statement using raw SQLite API (bypasses Nim's ? counting).
  var stmt: sqlite3lib.PStmt
  let rc = sqlite3lib.prepare_v2(b.db, cstring(sql), cint(-1), stmt, nil)
  if rc != sqlite3lib.SQLITE_OK:
    raise newException(DbError, rawErrMsg(b.db))
  let stepRc = sqlite3lib.step(stmt)
  discard sqlite3lib.finalize(stmt)
  if stepRc notin {sqlite3lib.SQLITE_DONE, sqlite3lib.SQLITE_ROW}:
    raise newException(DbError, rawErrMsg(b.db))
  result.affected = int64(sqlite3lib.changes(b.db))
  result.lastId   = sqlite3lib.last_insert_rowid(b.db)

proc query*(b: Backend, sqlStr: string): QueryResult =
  ## Execute a SELECT using raw SQLite API (bypasses Nim's ? counting).
  result.isQuery = true
  var stmt: sqlite3lib.PStmt
  let rc = sqlite3lib.prepare_v2(b.db, cstring(sqlStr), cint(-1), stmt, nil)
  if rc != sqlite3lib.SQLITE_OK:
    raise newException(DbError, rawErrMsg(b.db))
  let ncols = sqlite3lib.column_count(stmt)
  # Populate column metadata before stepping — available from the compiled statement
  # even for zero-row results. This prevents sending a 0-column result set to clients.
  for i in 0 ..< ncols:
    let nm  = $sqlite3lib.column_name(stmt, int32(i))
    let typ = sqlite3lib.column_decltype(stmt, int32(i))
    result.cols.add(ColInfo(name: nm, typ: if typ.isNil: "" else: $typ))
  while true:
    let stepRc = sqlite3lib.step(stmt)
    if stepRc == sqlite3lib.SQLITE_DONE: break
    if stepRc != sqlite3lib.SQLITE_ROW:
      discard sqlite3lib.finalize(stmt)
      raise newException(DbError, rawErrMsg(b.db))
    var row: seq[string]
    for i in 0 ..< ncols:
      let v = sqlite3lib.column_text(stmt, int32(i))
      row.add(if v.isNil: "" else: $v)
    result.rows.add(row)
  discard sqlite3lib.finalize(stmt)

proc tableList*(b: Backend): seq[string] =
  ## Returns user tables (excludes internal _mysqlite_* tables).
  for row in b.db.rows(sql"SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE '!_%' ESCAPE '!' ORDER BY name"):
    result.add(row[0])

proc tableListFull*(b: Backend): seq[tuple[name, ttype: string]] =
  ## Returns tables AND views with their type ('BASE TABLE' or 'VIEW').
  for row in b.db.rows(sql"SELECT name, type FROM sqlite_master WHERE type IN ('table','view') AND name NOT LIKE '!_%' ESCAPE '!' ORDER BY name"):
    result.add((name: row[0], ttype: if row[1] == "view": "VIEW" else: "BASE TABLE"))

proc tableInfo*(b: Backend, table: string): seq[tuple[cid: int, name, typ: string, notnull: bool, dflt: string, pk: int]] =
  let q = "PRAGMA table_info(" & table & ")"
  for row in b.db.rows(db_sqlite.sql(q)):
    result.add((cid: parseInt(row[0]), name: row[1], typ: row[2],
                notnull: row[3] == "1", dflt: row[4], pk: parseInt(row[5])))

proc indexList*(b: Backend, table: string): seq[tuple[name, origin: string, unique: bool]] =
  let q = "PRAGMA index_list(" & table & ")"
  for row in b.db.rows(db_sqlite.sql(q)):
    result.add((name: row[1], origin: row[3], unique: row[2] == "1"))

proc indexColumns*(b: Backend, idxName: string): seq[string] =
  ## Returns ordered column names for a given index via PRAGMA index_info.
  let q = "PRAGMA index_info(" & idxName & ")"
  for row in b.db.rows(db_sqlite.sql(q)):
    result.add(row[2])   # col 2 = column name

proc foreignKeyList*(b: Backend, table: string):
    seq[tuple[id: int, fromCol, toTable, toCol, onUpdate, onDelete: string]] =
  ## PRAGMA foreign_key_list: each FK row → child column + referenced table/column.
  let q = "PRAGMA foreign_key_list(" & table & ")"
  for row in b.db.rows(db_sqlite.sql(q)):
    # cols: id, seq, table, from, to, on_update, on_delete, match
    result.add((id: parseInt(row[0]),
                fromCol:  row[3],
                toTable:  row[2],
                toCol:    row[4],
                onUpdate: row[5],
                onDelete: row[6]))

proc tableSchema*(b: Backend, table: string): string =
  let q = "SELECT sql FROM sqlite_master WHERE type='table' AND name=?"
  for row in b.db.rows(sql(q), table):
    return row[0]
  return ""

proc isSelectLike(s: string): bool =
  let low = s.toLowerAscii().strip()
  low.startsWith("select") or low.startsWith("pragma") or
  low.startsWith("explain") or low.startsWith("with")

proc run*(b: Backend, sqlStr: string): QueryResult =
  ## Auto-detect whether this is a query or DML and call the right proc.
  if isSelectLike(sqlStr):
    return b.query(sqlStr)
  else:
    return b.exec(sqlStr)
