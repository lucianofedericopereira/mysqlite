## Internal SQLite ABI wrapper — single import boundary for sqlite3_abi.
## All other modules import this module; none import sqlite3_abi directly.
import sqlite3_abi
export sqlite3_abi

type DbError* = object of CatchableError

# ---------------------------------------------------------------------------
# Nim-friendly callback types (use UncheckedArray for easy argv[i] indexing)
# ---------------------------------------------------------------------------
type
  SqliteScalarCb* = proc(ctx: ptr sqlite3_context, argc: cint,
                          argv: ptr UncheckedArray[ptr sqlite3_value]) {.cdecl.}
  SqliteStepCb*   = proc(ctx: ptr sqlite3_context, argc: cint,
                          argv: ptr UncheckedArray[ptr sqlite3_value]) {.cdecl.}
  SqliteFinalCb*  = proc(ctx: ptr sqlite3_context) {.cdecl.}

# ---------------------------------------------------------------------------
# Lifecycle
# ---------------------------------------------------------------------------

proc openDb*(path: string): ptr sqlite3 =
  var db: ptr sqlite3
  let rc = sqlite3_open_v2(cstring(path), addr db,
                            SQLITE_OPEN_READWRITE or SQLITE_OPEN_CREATE, nil)
  if rc != SQLITE_OK:
    raise newException(DbError, "Cannot open database: " & path)
  result = db

proc closeDb*(db: ptr sqlite3) =
  discard sqlite3_close(db)

# ---------------------------------------------------------------------------
# Statement execution
# ---------------------------------------------------------------------------

proc exec*(db: ptr sqlite3, sql: string) =
  ## Execute a no-result-set statement.
  var stmt: ptr sqlite3_stmt
  let rc = sqlite3_prepare_v2(db, cstring(sql), -1, addr stmt, nil)
  if rc != SQLITE_OK:
    raise newException(DbError, $sqlite3_errmsg(db))
  let stepRc = sqlite3_step(stmt)
  discard sqlite3_finalize(stmt)
  if stepRc notin {SQLITE_DONE, SQLITE_ROW}:
    raise newException(DbError, $sqlite3_errmsg(db))

proc query*(db: ptr sqlite3, sql: string): seq[seq[string]] =
  ## Execute a SELECT and return all rows.
  var stmt: ptr sqlite3_stmt
  let rc = sqlite3_prepare_v2(db, cstring(sql), -1, addr stmt, nil)
  if rc != SQLITE_OK:
    raise newException(DbError, $sqlite3_errmsg(db))
  defer: discard sqlite3_finalize(stmt)
  let ncols = sqlite3_column_count(stmt)
  while true:
    let stepRc = sqlite3_step(stmt)
    if stepRc == SQLITE_DONE: break
    if stepRc != SQLITE_ROW:
      raise newException(DbError, $sqlite3_errmsg(db))
    var row = newSeq[string](ncols)
    for i in 0 ..< ncols:
      let p = sqlite3_column_text(stmt, i.cint)
      row[i] = if p == nil: "" else: $p
    result.add(row)

# ---------------------------------------------------------------------------
# Prepared statements
# ---------------------------------------------------------------------------

proc prepare*(db: ptr sqlite3, sql: string): ptr sqlite3_stmt =
  var stmt: ptr sqlite3_stmt
  let rc = sqlite3_prepare_v2(db, cstring(sql), -1, addr stmt, nil)
  if rc != SQLITE_OK:
    raise newException(DbError, $sqlite3_errmsg(db))
  result = stmt

proc bindText*(stmt: ptr sqlite3_stmt, idx: int, val: string) =
  discard sqlite3_bind_text(stmt, idx.cint, cstring(val), val.len.cint, SQLITE_TRANSIENT)

proc bindInt*(stmt: ptr sqlite3_stmt, idx: int, val: int64) =
  discard sqlite3_bind_int64(stmt, idx.cint, val)

proc bindNull*(stmt: ptr sqlite3_stmt, idx: int) =
  discard sqlite3_bind_null(stmt, idx.cint)

proc step*(stmt: ptr sqlite3_stmt): bool =
  ## Returns true if a row is available, false on SQLITE_DONE, raises on error.
  let rc = sqlite3_step(stmt)
  if rc == SQLITE_ROW: return true
  if rc == SQLITE_DONE: return false
  raise newException(DbError, "sqlite3_step error: " & $rc)

proc columnText*(stmt: ptr sqlite3_stmt, col: int): string =
  let p = sqlite3_column_text(stmt, col.cint)
  if p == nil: "" else: $p

proc columnInt*(stmt: ptr sqlite3_stmt, col: int): int64 =
  sqlite3_column_int64(stmt, col.cint)

proc finalize*(stmt: ptr sqlite3_stmt) =
  discard sqlite3_finalize(stmt)

proc reset*(stmt: ptr sqlite3_stmt) =
  discard sqlite3_reset(stmt)

# ---------------------------------------------------------------------------
# Metadata
# ---------------------------------------------------------------------------

proc lastInsertId*(db: ptr sqlite3): int64 =
  sqlite3_last_insert_rowid(db)

proc changes*(db: ptr sqlite3): int =
  sqlite3_changes(db).int

# ---------------------------------------------------------------------------
# Parameterized helpers (prepare + bind + step)
# ---------------------------------------------------------------------------

proc queryBound*(db: ptr sqlite3, sql: string, args: openArray[string]): seq[seq[string]] =
  var stmt = prepare(db, sql)
  defer: finalize(stmt)
  for i, arg in args:
    bindText(stmt, i + 1, arg)
  let ncols = sqlite3_column_count(stmt)
  while step(stmt):
    var row = newSeq[string](ncols)
    for i in 0 ..< ncols:
      row[i] = columnText(stmt, i)
    result.add(row)

proc execBound*(db: ptr sqlite3, sql: string, args: openArray[string]) =
  var stmt = prepare(db, sql)
  defer: finalize(stmt)
  for i, arg in args:
    bindText(stmt, i + 1, arg)
  discard step(stmt)

proc getValue*(db: ptr sqlite3, sql: string, args: openArray[string]): string =
  let rows = queryBound(db, sql, args)
  if rows.len > 0 and rows[0].len > 0: rows[0][0] else: ""

# ---------------------------------------------------------------------------
# Custom function registration
# ---------------------------------------------------------------------------

proc registerFunction*(db: ptr sqlite3, name: string, nArgs: int,
                       fn: SqliteScalarCb) =
  ## Register a scalar user-defined function.
  ## Route through pointer to bypass Nim's proc-type GC-safety check.
  type SQFunc = proc(a1: ptr sqlite3_context; a2: cint;
                     a3: ptr ptr sqlite3_value) {.cdecl, gcsafe, raises: [].}
  let fnPtr = cast[pointer](fn)
  let rc = sqlite3_create_function_v2(
    db, cstring(name), nArgs.cint,
    SQLITE_UTF8 or SQLITE_DETERMINISTIC,
    nil, cast[SQFunc](fnPtr), nil, nil, nil)
  if rc != SQLITE_OK:
    raise newException(DbError, "registerFunction failed: " & name)

proc registerAggregate*(db: ptr sqlite3, name: string, nArgs: int,
                         step: SqliteStepCb, final: SqliteFinalCb) =
  ## Register an aggregate user-defined function.
  type
    SQStep  = proc(a1: ptr sqlite3_context; a2: cint;
                   a3: ptr ptr sqlite3_value) {.cdecl, gcsafe, raises: [].}
    SQFinal = proc(a1: ptr sqlite3_context) {.cdecl, gcsafe, raises: [].}
  let stepPtr  = cast[pointer](step)
  let finalPtr = cast[pointer](final)
  discard sqlite3_create_function_v2(
    db, cstring(name), nArgs.cint, SQLITE_UTF8,
    nil, nil, cast[SQStep](stepPtr), cast[SQFinal](finalPtr), nil)
