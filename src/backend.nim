## SQLite backend — wraps src/sqlite.nim (nim-sqlite3-abi).
import ./sqlite as sq
export sq.DbError
import std/[strutils]
import ./functions as funcs

type
  Backend* = ref object
    db*:   ptr sqlite3
    path*: string

proc open*(path: string): Backend =
  result = Backend(path: path)
  result.db = sq.openDb(path)
  # Enable WAL for better ACID durability
  sq.exec(result.db, "PRAGMA journal_mode=WAL")
  sq.exec(result.db, "PRAGMA foreign_keys=ON")
  sq.exec(result.db, "PRAGMA synchronous=FULL")
  # Register MySQL-compatible functions
  funcs.registerAll(result.db)

proc close*(b: Backend) =
  sq.closeDb(b.db)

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

proc exec*(b: Backend, sql: string): QueryResult {.discardable.} =
  ## Execute a DML/DDL statement using raw SQLite API.
  var stmt: ptr sqlite3_stmt
  let rc = sqlite3_prepare_v2(b.db, cstring(sql), -1, addr stmt, nil)
  if rc != SQLITE_OK:
    raise newException(DbError, $sqlite3_errmsg(b.db))
  let stepRc = sqlite3_step(stmt)
  discard sqlite3_finalize(stmt)
  if stepRc notin {SQLITE_DONE, SQLITE_ROW}:
    raise newException(DbError, $sqlite3_errmsg(b.db))
  result.affected = sqlite3_changes(b.db).int64
  result.lastId   = sqlite3_last_insert_rowid(b.db)

proc query*(b: Backend, sqlStr: string): QueryResult =
  ## Execute a SELECT using raw SQLite API.
  result.isQuery = true
  var stmt: ptr sqlite3_stmt
  let rc = sqlite3_prepare_v2(b.db, cstring(sqlStr), -1, addr stmt, nil)
  if rc != SQLITE_OK:
    raise newException(DbError, $sqlite3_errmsg(b.db))
  let ncols = sqlite3_column_count(stmt)
  # Populate column metadata before stepping
  for i in 0 ..< ncols:
    let nm  = $sqlite3_column_name(stmt, i.cint)
    let typ = sqlite3_column_decltype(stmt, i.cint)
    result.cols.add(ColInfo(name: nm, typ: if typ.isNil: "" else: $typ))
  while true:
    let stepRc = sqlite3_step(stmt)
    if stepRc == SQLITE_DONE: break
    if stepRc != SQLITE_ROW:
      discard sqlite3_finalize(stmt)
      raise newException(DbError, $sqlite3_errmsg(b.db))
    var row: seq[string]
    for i in 0 ..< ncols:
      let v = sqlite3_column_text(stmt, i.cint)
      row.add(if v.isNil: "" else: $v)
    result.rows.add(row)
  discard sqlite3_finalize(stmt)

# ---------------------------------------------------------------------------
# Parameterized helpers (for stored procs and internal use)
# ---------------------------------------------------------------------------

proc execBound*(b: Backend, sql: string, args: varargs[string]) =
  ## Execute a parameterized DML statement.
  sq.execBound(b.db, sql, @args)

proc queryBound*(b: Backend, sql: string, args: varargs[string]): seq[seq[string]] =
  ## Execute a parameterized SELECT.
  sq.queryBound(b.db, sql, @args)

proc getValue*(b: Backend, sql: string, args: varargs[string]): string =
  ## Return the first column of the first row, or "" if no rows.
  sq.getValue(b.db, sql, @args)

# ---------------------------------------------------------------------------
# Metadata procs
# ---------------------------------------------------------------------------

proc tableList*(b: Backend): seq[string] =
  ## Returns user tables (excludes internal _mysqlite_* tables).
  for row in sq.query(b.db, "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE '!_%' ESCAPE '!' ORDER BY name"):
    result.add(row[0])

proc tableListFull*(b: Backend): seq[tuple[name, ttype: string]] =
  ## Returns tables AND views with their type ('BASE TABLE' or 'VIEW').
  for row in sq.query(b.db, "SELECT name, type FROM sqlite_master WHERE type IN ('table','view') AND name NOT LIKE '!_%' ESCAPE '!' ORDER BY name"):
    result.add((name: row[0], ttype: if row[1] == "view": "VIEW" else: "BASE TABLE"))

proc tableInfo*(b: Backend, table: string): seq[tuple[cid: int, name, typ: string, notnull: bool, dflt: string, pk: int]] =
  let q = "PRAGMA table_info(" & table & ")"
  for row in sq.query(b.db, q):
    result.add((cid: parseInt(row[0]), name: row[1], typ: row[2],
                notnull: row[3] == "1", dflt: row[4], pk: parseInt(row[5])))

proc indexList*(b: Backend, table: string): seq[tuple[name, origin: string, unique: bool]] =
  let q = "PRAGMA index_list(" & table & ")"
  for row in sq.query(b.db, q):
    result.add((name: row[1], origin: row[3], unique: row[2] == "1"))

proc indexColumns*(b: Backend, idxName: string): seq[string] =
  ## Returns ordered column names for a given index via PRAGMA index_info.
  let q = "PRAGMA index_info(" & idxName & ")"
  for row in sq.query(b.db, q):
    result.add(row[2])   # col 2 = column name

proc foreignKeyList*(b: Backend, table: string):
    seq[tuple[id: int, fromCol, toTable, toCol, onUpdate, onDelete: string]] =
  ## PRAGMA foreign_key_list: each FK row → child column + referenced table/column.
  let q = "PRAGMA foreign_key_list(" & table & ")"
  for row in sq.query(b.db, q):
    # cols: id, seq, table, from, to, on_update, on_delete, match
    result.add((id: parseInt(row[0]),
                fromCol:  row[3],
                toTable:  row[2],
                toCol:    row[4],
                onUpdate: row[5],
                onDelete: row[6]))

proc tableSchema*(b: Backend, table: string): string =
  let rows = sq.queryBound(b.db, "SELECT sql FROM sqlite_master WHERE type='table' AND name=?", [table])
  if rows.len > 0: rows[0][0] else: ""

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
