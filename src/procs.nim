## Stored procedure storage + Nim-based interpreter.
## Handles CREATE PROCEDURE, DROP PROCEDURE, CALL.
import db_connector/db_sqlite
import std/[strutils, tables]
import ./backend

const MAX_LOOP_ITERS = 10_000

# ---------------------------------------------------------------------------
# Storage
# ---------------------------------------------------------------------------

proc ensureProcTable*(b: Backend) =
  b.db.exec(sql"""CREATE TABLE IF NOT EXISTS _mysqlite_procs (
    name  TEXT PRIMARY KEY COLLATE NOCASE,
    params TEXT NOT NULL DEFAULT '',
    body   TEXT NOT NULL DEFAULT ''
  )""")

proc saveProc*(b: Backend, name, params, body: string) =
  b.db.exec(sql"INSERT OR REPLACE INTO _mysqlite_procs(name,params,body) VALUES(?,?,?)",
            name.toLowerAscii(), params, body)

proc loadProc*(b: Backend, name: string): tuple[params, body: string] =
  for row in b.db.rows(sql"SELECT params, body FROM _mysqlite_procs WHERE name=?",
                        name.toLowerAscii()):
    return (params: row[0], body: row[1])
  raise newException(ValueError, "PROCEDURE " & name & " does not exist")

proc dropProc*(b: Backend, name: string, ifExists: bool = false) =
  let count = b.db.getValue(sql"SELECT COUNT(*) FROM _mysqlite_procs WHERE name=?",
                             name.toLowerAscii())
  if count == "0" and not ifExists:
    raise newException(ValueError, "PROCEDURE " & name & " does not exist")
  b.db.exec(sql"DELETE FROM _mysqlite_procs WHERE name=?", name.toLowerAscii())

proc listProcs*(b: Backend): seq[tuple[name, params: string]] =
  for row in b.db.rows(sql"SELECT name, params FROM _mysqlite_procs ORDER BY name"):
    result.add((name: row[0], params: row[1]))

# ---------------------------------------------------------------------------
# Word-boundary keyword detection
# ---------------------------------------------------------------------------

proc isWordChar(c: char): bool = c in {'a'..'z', 'A'..'Z', '0'..'9', '_'}

proc wordAt(s: string, i: int, kw: string): bool =
  if i + kw.len > s.len: return false
  if s[i ..< i + kw.len].toLowerAscii() != kw: return false
  let before = i == 0 or not isWordChar(s[i - 1])
  let after  = i + kw.len >= s.len or not isWordChar(s[i + kw.len])
  result = before and after

# ---------------------------------------------------------------------------
# Top-level statement splitter — respects IF/WHILE/CASE/LOOP depth
# ---------------------------------------------------------------------------

proc splitBody*(body: string): seq[string] =
  var depth = 0
  var current = ""
  var i = 0
  let s = body.strip()
  while i < s.len:
    if wordAt(s, i, "if") or wordAt(s, i, "while") or
       wordAt(s, i, "case") or wordAt(s, i, "loop") or
       wordAt(s, i, "repeat"):
      inc depth
      current.add(s[i])
    elif wordAt(s, i, "end"):
      if depth > 0: dec depth
      current.add(s[i])
    elif s[i] == ';' and depth == 0:
      let t = current.strip()
      let tl = t.toLowerAscii()
      if t.len > 0 and tl notin ["begin", "end"]:
        result.add(t)
      current = ""
      inc i
      continue
    else:
      current.add(s[i])
    inc i
  let t = current.strip()
  let tl = t.toLowerAscii()
  if t.len > 0 and tl notin ["begin", "end"]:
    result.add(t)

# ---------------------------------------------------------------------------
# Execution environment
# ---------------------------------------------------------------------------

type ProcEnv* = object
  vars*: Table[string, string]
  b*:    Backend

proc substVars*(env: ProcEnv, sql: string): string =
  ## Replace declared variable names with their quoted values (word-boundary safe).
  result = sql
  for name, val in env.vars:
    var i = 0
    var buf = ""
    while i < result.len:
      if wordAt(result, i, name):
        buf.add("'" & val.replace("'", "''") & "'")
        i += name.len
      else:
        buf.add(result[i])
        inc i
    result = buf

proc evalExpr*(env: ProcEnv, expr: string): string =
  let e = env.substVars(expr)
  try:
    let r = env.b.query("SELECT (" & e & ") AS _r")
    if r.rows.len > 0 and r.rows[0].len > 0:
      return r.rows[0][0]
  except: discard
  result = e

proc evalCond*(env: ProcEnv, cond: string): bool =
  let c = env.substVars(cond)
  try:
    let r = env.b.query("SELECT CASE WHEN (" & c & ") THEN 1 ELSE 0 END AS _r")
    if r.rows.len > 0 and r.rows[0].len > 0:
      return r.rows[0][0] == "1"
  except: discard
  result = false

# ---------------------------------------------------------------------------
# Forward declaration
# ---------------------------------------------------------------------------

proc execBody*(env: var ProcEnv, body: string): seq[QueryResult]

# ---------------------------------------------------------------------------
# IF block executor
# ---------------------------------------------------------------------------

proc execIf*(env: var ProcEnv, stmt: string): seq[QueryResult] =
  ## IF cond THEN ... [ELSEIF cond THEN ...] [ELSE ... ^1] END IF
  let low = stmt.toLowerAscii()
  let thenPos = low.find(" then")
  if thenPos < 0: return
  let cond = stmt[3 ..< thenPos].strip()
  let bodyPart = stmt[thenPos + 5 .. ^1]
  let bLow = bodyPart.toLowerAscii()

  type Branch = tuple[cond: string, body: string]
  var branches: seq[Branch]
  branches.add((cond: cond, body: ""))
  var inElse = false
  var elseBody = ""
  var depth = 0
  var cur = ""
  var i = 0

  while i < bodyPart.len:
    if wordAt(bLow, i, "if") or wordAt(bLow, i, "while") or
       wordAt(bLow, i, "case") or wordAt(bLow, i, "loop"):
      inc depth; cur.add(bodyPart[i])
    elif wordAt(bLow, i, "end") and depth > 0:
      dec depth; cur.add(bodyPart[i])
    elif wordAt(bLow, i, "end") and depth == 0:
      break
    elif wordAt(bLow, i, "elseif") and depth == 0:
      if not inElse: branches[^1].body = cur.strip()
      cur = ""; i += 6
      let restLow = bLow[i .. ^1]
      let tPos = restLow.find(" then")
      if tPos < 0: break
      let elseifCond = bodyPart[i ..< i + tPos].strip()
      branches.add((cond: elseifCond, body: ""))
      i += tPos + 5; continue
    elif wordAt(bLow, i, "else") and depth == 0:
      if not inElse: branches[^1].body = cur.strip()
      cur = ""; inElse = true; i += 4; continue
    else:
      cur.add(bodyPart[i])
    inc i

  if inElse: elseBody = cur.strip()
  else: branches[^1].body = cur.strip()

  for branch in branches:
    if evalCond(env, branch.cond):
      return execBody(env, branch.body)
  if elseBody.len > 0:
    return execBody(env, elseBody)

# ---------------------------------------------------------------------------
# WHILE block executor
# ---------------------------------------------------------------------------

proc execWhile*(env: var ProcEnv, stmt: string): seq[QueryResult] =
  ## WHILE cond DO ... END WHILE
  let low = stmt.toLowerAscii()
  let doPos = low.find(" do")
  if doPos < 0: return
  let cond = stmt[6 ..< doPos].strip()
  var bodyPart = stmt[doPos + 3 .. ^1]
  let endPos = bodyPart.toLowerAscii().rfind("end")
  if endPos >= 0: bodyPart = bodyPart[0 ..< endPos]

  var iters = 0
  while evalCond(env, cond) and iters < MAX_LOOP_ITERS:
    result.add(execBody(env, bodyPart))
    inc iters

# ---------------------------------------------------------------------------
# Single statement executor
# ---------------------------------------------------------------------------

proc execStmt*(env: var ProcEnv, stmt: string): seq[QueryResult] =
  let s = stmt.strip()
  if s.len == 0: return
  let low = s.toLowerAscii()

  # DECLARE varname type [DEFAULT value]
  if low.startsWith("declare "):
    let parts = s.splitWhitespace()
    if parts.len >= 2:
      let varname = parts[1].toLowerAscii()
      var defVal = ""
      let defIdx = low.find(" default ")
      if defIdx >= 0:
        defVal = s[defIdx + 9 .. ^1].strip().strip(chars = {'\'', '"'})
      env.vars[varname] = defVal
    return

  # SET varname = expr
  if low.startsWith("set "):
    let rest = s[4.. ^1].strip()
    let eqIdx = rest.find('=')
    if eqIdx >= 0:
      let varname = rest[0 ..< eqIdx].strip().toLowerAscii()
                                      .strip(chars = {'@', '`', '"', '\''})
      let expr = rest[eqIdx + 1 .. ^1].strip()
      env.vars[varname] = evalExpr(env, expr)
    return

  # IF block
  if low.startsWith("if "):
    return execIf(env, s)

  # WHILE block
  if low.startsWith("while "):
    return execWhile(env, s)

  # SELECT ... INTO varname [FROM ... ^1]
  if low.startsWith("select ") and " into " in low:
    let intoIdx = low.find(" into ")
    let selectPart = s[0 ..< intoIdx]
    let afterInto = s[intoIdx + 6 .. ^1].strip()
    let varname = afterInto.splitWhitespace()[0].toLowerAscii()
                                                 .strip(chars = {'`', '"', '\''})
    var finalSql = selectPart
    let fromIdx = low.find(" from ", intoIdx)
    if fromIdx >= 0: finalSql.add(s[fromIdx.. ^1])
    finalSql = env.substVars(finalSql)
    try:
      let r = env.b.query(finalSql)
      if r.rows.len > 0 and r.rows[0].len > 0:
        env.vars[varname] = r.rows[0][0]
    except: discard
    return

  # Regular SQL — substitute vars and run
  let finalSql = env.substVars(s)
  try:
    let r = env.b.run(finalSql)
    result.add(r)
  except: discard

# ---------------------------------------------------------------------------
# Body executor
# ---------------------------------------------------------------------------

proc execBody*(env: var ProcEnv, body: string): seq[QueryResult] =
  for stmt in splitBody(body):
    result.add(execStmt(env, stmt))

# ---------------------------------------------------------------------------
# Parsing: CREATE PROCEDURE
# ---------------------------------------------------------------------------

proc parseCreateProc*(sql: string): tuple[name, params, body: string] =
  let low = sql.toLowerAscii()
  let procIdx = low.find("procedure")
  if procIdx < 0: raise newException(ValueError, "Not CREATE PROCEDURE")
  let afterProc = sql[procIdx + 9 .. ^1].strip()

  let parenOpen = afterProc.find('(')
  if parenOpen < 0: raise newException(ValueError, "Missing ( in CREATE PROCEDURE")
  let name = afterProc[0 ..< parenOpen].strip().toLowerAscii()
             .strip(chars = {'`', '"', '\''})

  var depth = 0; var i = parenOpen
  while i < afterProc.len:
    if afterProc[i] == '(':
      inc depth
    elif afterProc[i] == ')':
      dec depth
      if depth == 0: break
    inc i
  let params = afterProc[parenOpen + 1 ..< i]

  let rest = afterProc[i + 1 .. ^1].strip()
  let restLow = rest.toLowerAscii()
  let beginIdx = restLow.find("begin")
  if beginIdx < 0: raise newException(ValueError, "Missing BEGIN")

  var depth2 = 0; var j = beginIdx
  while j < rest.len:
    if wordAt(restLow, j, "begin"): inc depth2; j += 5; continue
    elif wordAt(restLow, j, "end"):
      dec depth2
      if depth2 == 0: break
      j += 3; continue
    inc j
  let body = rest[beginIdx + 5 ..< j].strip()

  result = (name: name, params: params, body: body)

# ---------------------------------------------------------------------------
# Parsing: CALL
# ---------------------------------------------------------------------------

proc parseCall*(sql: string): tuple[name: string, args: seq[string]] =
  let low = sql.toLowerAscii()
  let callIdx = low.find("call")
  if callIdx < 0: raise newException(ValueError, "Not CALL")
  let after = sql[callIdx + 4 .. ^1].strip()
  let parenOpen = after.find('(')
  if parenOpen < 0:
    return (name: after.strip().toLowerAscii(), args: @[])
  let name = after[0 ..< parenOpen].strip().toLowerAscii()
             .strip(chars = {'`', '"', '\''})
  let parenClose = after.rfind(')')
  let argsStr = if parenClose > parenOpen: after[parenOpen + 1 ..< parenClose] else: ""
  var args: seq[string]
  if argsStr.strip().len > 0:
    for a in argsStr.split(','):
      args.add(a.strip().strip(chars = {'\'', '"', '`'}))
  result = (name: name, args: args)

# ---------------------------------------------------------------------------
# Public entry point: CALL procName(args)
# ---------------------------------------------------------------------------

proc callProc*(b: Backend, name: string, args: seq[string]): seq[QueryResult] =
  let (paramsStr, body) = b.loadProc(name)

  var env = ProcEnv(vars: initTable[string, string](), b: b)

  # Parse parameter names (skip IN/OUT/INOUT prefix)
  var paramNames: seq[string]
  for p in paramsStr.split(','):
    let pwords = p.strip().splitWhitespace()
    if pwords.len == 0: continue
    let nameIdx = if pwords[0].toLowerAscii() in ["in", "out", "inout"]: 1 else: 0
    if nameIdx < pwords.len:
      paramNames.add(pwords[nameIdx].strip(chars = {'`', '"', '\''}).toLowerAscii())

  for i, pname in paramNames:
    env.vars[pname] = if i < args.len: args[i] else: ""

  result = execBody(env, body)
