## Maps SQLite error messages to MySQL error codes and state strings.
## This is critical for ACID compliance — apps rely on specific error codes.
import std/[strutils, sequtils]

type
  MysqlError* = object
    code*:     uint16
    sqlState*: string
    msg*:      string

const
  # MySQL error codes
  ER_DUP_ENTRY*            = 1062u16
  ER_BAD_NULL_ERROR*       = 1048u16
  ER_NO_REFERENCED_ROW_2*  = 1452u16
  ER_ROW_IS_REFERENCED_2*  = 1451u16
  ER_PARSE_ERROR*          = 1064u16
  ER_NO_SUCH_TABLE*        = 1146u16
  ER_BAD_FIELD_ERROR*      = 1054u16
  ER_TABLE_EXISTS_ERROR*   = 1050u16
  ER_CANT_DROP_FIELD_OR_KEY* = 1091u16
  ER_DUP_KEYNAME*          = 1061u16
  ER_WRONG_VALUE_COUNT_ON_ROW* = 1136u16
  ER_DATA_TOO_LONG*        = 1406u16
  ER_NOT_SUPPORTED_YET*    = 1235u16
  ER_UNKNOWN_ERROR*        = 1105u16

proc mapSqliteError*(msg: string): MysqlError =
  ## Convert a SQLite error message into the closest MySQL error.
  let low = msg.toLowerAscii()

  # UNIQUE constraint failed: table.column
  if "unique constraint failed" in low:
    let detail = msg.replace("UNIQUE constraint failed: ", "")
                    .replace("unique constraint failed: ", "")
    let parts = detail.split('.')
    let tablePart = if parts.len > 0: parts[0] else: ""
    let colPart   = if parts.len > 1: parts[1] else: detail
    return MysqlError(
      code:     ER_DUP_ENTRY,
      sqlState: "23000",
      msg:      "Duplicate entry for key '" & colPart.strip() & "' in table '" & tablePart.strip() & "'")

  # NOT NULL constraint failed
  if "not null constraint failed" in low:
    let col = msg.split(':')[^1].strip()
    return MysqlError(
      code:     ER_BAD_NULL_ERROR,
      sqlState: "23000",
      msg:      "Column '" & col & "' cannot be null")

  # FOREIGN KEY constraint failed (insert/update)
  if "foreign key constraint failed" in low:
    return MysqlError(
      code:     ER_NO_REFERENCED_ROW_2,
      sqlState: "23000",
      msg:      "Cannot add or update a child row: a foreign key constraint fails")

  # Table already exists
  if "already exists" in low and "table" in low:
    let tbl = msg.split('"').filterIt(it.len > 0 and it != " ")
    let name = if tbl.len > 0: tbl[0] else: ""
    return MysqlError(
      code:     ER_TABLE_EXISTS_ERROR,
      sqlState: "42S01",
      msg:      "Table '" & name & "' already exists")

  # No such table
  if "no such table" in low:
    let tbl = msg.replace("no such table: ", "").replace("No such table: ", "")
    return MysqlError(
      code:     ER_NO_SUCH_TABLE,
      sqlState: "42S02",
      msg:      "Table '" & tbl.strip() & "' doesn't exist")

  # No such column
  if "no such column" in low or "table has no column" in low:
    return MysqlError(
      code:     ER_BAD_FIELD_ERROR,
      sqlState: "42S22",
      msg:      msg)

  # Syntax / parse error
  if "syntax error" in low or "parse error" in low or "unrecognized token" in low:
    return MysqlError(
      code:     ER_PARSE_ERROR,
      sqlState: "42000",
      msg:      "You have an error in your SQL syntax: " & msg)

  # Wrong number of values
  if "expected" in low and "columns" in low and "values" in low:
    return MysqlError(
      code:     ER_WRONG_VALUE_COUNT_ON_ROW,
      sqlState: "21S01",
      msg:      msg)

  # Default: unknown error
  return MysqlError(
    code:     ER_UNKNOWN_ERROR,
    sqlState: "HY000",
    msg:      msg)

proc buildErrPacket*(e: MysqlError): string =
  ## Build a MySQL ERR packet from a MysqlError.
  result = "\xFF"
  result.add(char(e.code and 0xFF))
  result.add(char((e.code shr 8) and 0xFF))
  result.add("#")
  let st = if e.sqlState.len >= 5: e.sqlState[0..4] else: e.sqlState & "     "
  result.add(st[0..4])
  result.add(e.msg)
