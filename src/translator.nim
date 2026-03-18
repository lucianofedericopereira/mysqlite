## Translates MySQL SQL to SQLite-compatible SQL.
## Pure strutils — no regex dependency.
import std/[strutils, sequtils]

type
  QueryKind* = enum
    qkSQL             ## Regular SQL to run against SQLite
    qkOK              ## Return OK immediately (SET, USE, etc.)
    qkShowTables      ## SHOW [FULL] TABLES
    qkShowColumns     ## SHOW COLUMNS / DESCRIBE
    qkShowIndex       ## SHOW INDEX FROM table
    qkShowVariables   ## SHOW VARIABLES [LIKE ...]
    qkShowStatus      ## SHOW STATUS
    qkShowDatabases   ## SHOW DATABASES
    qkShowCreateTable ## SHOW CREATE TABLE
    qkSelectVars      ## SELECT @@var [, ...]
    qkUseDb           ## USE db
    qkCreateProc      ## CREATE PROCEDURE
    qkDropProc        ## DROP PROCEDURE [IF EXISTS]
    qkCallProc        ## CALL procName(args)
    qkShowWarnings    ## SHOW WARNINGS
    qkShowProcedures  ## SHOW PROCEDURE STATUS
    qkShowTableStatus ## SHOW TABLE STATUS
    qkShowCollation   ## SHOW COLLATION
    qkShowCharset     ## SHOW CHARACTER SET / SHOW CHARSET
    qkShowEngines     ## SHOW ENGINES
    qkShowGrants      ## SHOW GRANTS
    qkShowTriggers    ## SHOW TRIGGERS
    qkAlterModify     ## ALTER TABLE MODIFY/CHANGE COLUMN — needs reconstruction
    qkPrepareStmt       ## PREPARE name FROM 'sql'
    qkExecuteStmt       ## EXECUTE name [USING @v1, ...]
    qkDeallocateStmt    ## DEALLOCATE PREPARE name
    qkShowCreateTrigger  ## SHOW CREATE TRIGGER name
    qkShowProcesslist    ## SHOW PROCESSLIST
    qkShowCreateProc     ## SHOW CREATE PROCEDURE name
    qkCreateTableLike    ## CREATE TABLE t LIKE other

  TranslatedQuery* = object
    kind*:     QueryKind
    sql*:      string        ## translated SQL
    table*:    string        ## table / db name
    param*:    string        ## LIKE pattern for SHOW VARIABLES
    extraSql*: seq[string]   ## additional statements to run after sql (FTS, etc.)

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

proc stripBackticks*(s: string): string =
  s.strip(chars = {'`', '"', '\''})

proc words(s: string): seq[string] =
  ## Split on whitespace, skip empty.
  for w in s.splitWhitespace(): result.add(w)

proc extractIdent(sql: string): string =
  ## Return last whitespace-delimited token that looks like an identifier.
  let parts = sql.strip().splitWhitespace()
  if parts.len > 0:
    result = parts[^1].stripBackticks()

proc matchesLow(low, prefix: string): bool =
  ## True if lowercased sql starts with prefix (with word boundary).
  low.startsWith(prefix)

# ---------------------------------------------------------------------------
# Multi-word pattern matching on lowercased token list
# ---------------------------------------------------------------------------

proc matchWords(tokens: seq[string], patterns: varargs[string]): bool =
  if tokens.len < patterns.len: return false
  for i, p in patterns:
    if tokens[i] != p: return false
  return true

# ---------------------------------------------------------------------------
# CREATE TABLE transformer (strutils only)
# ---------------------------------------------------------------------------

proc removeTableOptions(sql: string): string =
  ## Strip everything after the last ')' — that's where MySQL table options live.
  let lastParen = sql.rfind(')')
  if lastParen < 0: return sql
  result = sql[0..lastParen]

proc removeWord(s, word: string): string =
  ## Case-insensitive removal of a whole word.
  var i = 0
  result = ""
  let low = s.toLowerAscii()
  let wlow = word.toLowerAscii()
  while i < s.len:
    if low[i..min(i+wlow.len-1, low.len-1)] == wlow:
      # Check word boundary
      let before = i == 0 or not (s[i-1] in IdentChars)
      let after  = i + wlow.len >= s.len or not (s[i + wlow.len] in IdentChars)
      if before and after:
        i += wlow.len
        # skip trailing spaces
        while i < s.len and s[i] == ' ': inc i
        continue
    result.add(s[i])
    inc i

proc removeSection(s, startWord: string): string =
  ## Remove from startWord (case-insensitive) to next comma or end of line.
  let low = s.toLowerAscii()
  let wlow = startWord.toLowerAscii()
  var i = low.find(wlow)
  if i < 0: return s
  # Check it's a word boundary (not inside identifier)
  if i > 0 and s[i-1] in IdentChars: return s
  let endIdx = s.find(',', i)
  if endIdx < 0:
    result = s[0..<i].strip(leading = false)
  else:
    result = s[0..<i] & s[endIdx+1..^1]

proc replaceCI(s, sub, by: string): string =
  ## Case-insensitive replace, advances past each replacement to avoid loops.
  var tmp = s
  var pos = 0
  let subLow = sub.toLowerAscii()
  while pos < tmp.len:
    let f = tmp.toLowerAscii().find(subLow, pos)
    if f < 0: break
    tmp = tmp[0..<f] & by & tmp[f + sub.len .. ^1]
    pos = f + by.len
  tmp

proc transformColumnType(col: string): string =
  ## Replace MySQL column types with SQLite equivalents.
  var s = col

  # Parameterised int types → INTEGER
  var i = 0
  var r = ""
  let low = s.toLowerAscii()
  # Replace int(N) patterns
  for typ in ["tinyint", "smallint", "mediumint", "bigint", "int"]:
    let tlow = typ
    var pos = 0
    var res = ""
    let slow = s.toLowerAscii()
    while pos < s.len:
      let f = slow.find(tlow, pos)
      if f < 0:
        res.add(s[pos..^1]); break
      # Both word boundaries must be clear
      let after0 = f + tlow.len
      let before = f == 0 or not (s[f-1] in IdentChars)
      let after  = after0 >= s.len or not (s[after0] in IdentChars)
      if before and after:
        # Skip trailing (N) if present
        var endPos = after0
        var p = endPos
        while p < s.len and s[p] in {' ', '\t'}: inc p
        if p < s.len and s[p] == '(':
          let close = s.find(')', p)
          if close >= 0: endPos = close + 1
        res.add(s[pos..<f])
        res.add("INTEGER")
        pos = endPos
      else:
        res.add(s[pos..f])
        pos = f + 1
    s = res

  # varchar(N) → TEXT
  while true:
    let vPos = s.toLowerAscii().find("varchar(")
    if vPos < 0: break
    let close = s.find(')', vPos)
    if close < 0: break
    s = s[0..<vPos] & "TEXT" & s[close+1..^1]

  # decimal(M,D) → REAL
  while true:
    let vPos = s.toLowerAscii().find("decimal(")
    if vPos < 0: break
    let close = s.find(')', vPos)
    if close < 0: break
    s = s[0..<vPos] & "REAL" & s[close+1..^1]

  # enum(...) / set(...) → TEXT
  for kw in ["enum(", "set("]:
    while true:
      let vPos = s.toLowerAscii().find(kw)
      if vPos < 0: break
      let close = s.find(')', vPos)
      if close < 0: break
      s = s[0..<vPos] & "TEXT" & s[close+1..^1]

  # Simple replacements (order matters — longest first)
  for pair in [
    ("mediumtext", "TEXT"), ("longtext",   "TEXT"), ("tinytext",  "TEXT"),
    ("mediumblob", "BLOB"), ("longblob",   "BLOB"), ("tinyblob",  "BLOB"),
    ("datetime",   "TEXT"), ("timestamp",  "TEXT"),
    ("double",     "REAL"), ("float",      "REAL"),
    ("blob",       "BLOB"), ("text",       "TEXT"),
  ]:
    s = replaceCI(s, pair[0], pair[1])

  result = s

proc stripColPrefixes*(s: string): string =
  ## Strip col(N) length-only suffixes (N = digits only) from identifiers.
  ## Used to remove index column prefix annotations SQLite doesn't support.
  ## e.g. `name`(100) → `name`, col(255) → col
  var r = ""
  var i = 0
  while i < s.len:
    r.add(s[i])
    let justAdded = s[i]
    inc i
    if justAdded in {'a'..'z','A'..'Z','0'..'9','_','`'} and
       i < s.len and s[i] == '(':
      var j = i + 1
      while j < s.len and s[j] in {'0'..'9'}: inc j
      if j > i + 1 and j < s.len and s[j] == ')':
        i = j + 1   # skip (digits)
  result = r

proc transformCreateTable*(sql: string): string =
  var s = removeTableOptions(sql)

  # Normalize DEFAULT expressions to SQLite-compatible forms
  s = s.replace("DEFAULT NOW()", "DEFAULT CURRENT_TIMESTAMP")
  s = s.replace("DEFAULT now()", "DEFAULT CURRENT_TIMESTAMP")
  s = s.replace("DEFAULT CURRENT_TIMESTAMP()", "DEFAULT CURRENT_TIMESTAMP")
  s = s.replace("DEFAULT current_timestamp()", "DEFAULT CURRENT_TIMESTAMP")
  s = s.replace("DEFAULT CURRENT_DATE()", "DEFAULT CURRENT_DATE")
  s = s.replace("DEFAULT current_date()", "DEFAULT CURRENT_DATE")
  # MySQL PERSISTENT is SQLite STORED for generated columns
  s = s.replace(" PERSISTENT", " STORED")
  s = s.replace(" persistent", " STORED")

  # Remove ON UPDATE ... clauses (column-level timestamp auto-update)
  while true:
    let ouIdx = s.toLowerAscii().find("on update")
    if ouIdx < 0: break
    var endAt = ouIdx + "on update".len
    var depth = 0
    while endAt < s.len:
      if   s[endAt] == '(': inc depth
      elif s[endAt] == ')':
        if depth == 0: break
        dec depth
      elif s[endAt] == ',' and depth == 0: break
      inc endAt
    s = s[0 ..< ouIdx].strip(leading = false) & s[endAt .. ^1]

  # Remove column-level keywords
  for kw in ["AUTO_INCREMENT", "UNSIGNED", "ZEROFILL"]:
    s = removeWord(s, kw)

  # Remove CHARACTER SET xxx and COLLATE xxx (with optional value)
  while true:
    let pos = s.toLowerAscii().find("character set")
    if pos < 0: break
    var end2 = pos + "character set".len
    while end2 < s.len and s[end2] in {' ', '\t'}: inc end2
    while end2 < s.len and s[end2] in IdentChars + {'_'}: inc end2
    s = s[0..<pos] & s[end2..^1]

  while true:
    let pos = s.toLowerAscii().find("collate")
    if pos < 0: break
    var end2 = pos + "collate".len
    while end2 < s.len and s[end2] in {' ', '\t'}: inc end2
    while end2 < s.len and s[end2] in IdentChars + {'_'}: inc end2
    s = s[0..<pos] & s[end2..^1]

  # Remove COMMENT 'xxx'
  while true:
    let cPos = s.toLowerAscii().find("comment")
    if cPos < 0: break
    var p = cPos + "comment".len
    while p < s.len and s[p] in {' ', '\t'}: inc p
    if p >= s.len or s[p] != '\'': break
    inc p  # opening quote
    while p < s.len and s[p] != '\'': inc p
    if p < s.len: inc p  # closing quote
    s = s[0..<cPos] & s[p..^1]

  # Transform column types
  s = transformColumnType(s)

  # Strip column length prefixes from KEY/INDEX column lists
  # e.g., KEY idx (`col`(255)) → KEY idx (`col`)
  s = stripColPrefixes(s)

  # Add COLLATE NOCASE to TEXT columns so string equality is case-insensitive
  # (matches MySQL utf8mb4_unicode_ci default — 'user@Ex.com' = 'user@ex.com')
  block addNocase:
    var r = ""
    var i = 0
    let sl = s.toLowerAscii()
    while i < s.len:
      # Match word-boundary "text"
      if i + 4 <= s.len and sl[i ..< i + 4] == "text" and
         (i == 0 or sl[i - 1] notin IdentChars) and
         (i + 4 >= s.len or sl[i + 4] notin IdentChars):
        r.add("TEXT")
        inc i, 4
        # Skip spaces
        while i < s.len and s[i] in {' ', '\t'}: r.add(s[i]); inc i
        # Only add COLLATE NOCASE if not already there
        let sll = s.toLowerAscii()
        if i + 7 <= s.len and sll[i ..< i + 7] == "collate":
          discard  # already has a collation
        else:
          r.add("COLLATE NOCASE ")
      else:
        r.add(s[i]); inc i
    s = r

  # Remove trailing comma before closing paren
  let lastParen = s.rfind(')')
  if lastParen > 0:
    var prev = lastParen - 1
    while prev >= 0 and s[prev] in {' ', '\t', '\n', '\r'}: dec prev
    if prev >= 0 and s[prev] == ',':
      s = s[0..<prev] & s[lastParen..^1]

  # Collapse multiple spaces
  while s.contains("  "):
    s = s.replace("  ", " ")

  result = s

# ---------------------------------------------------------------------------
# DATE_ADD / DATE_SUB translator (forward-declared for transformSQL)
# ---------------------------------------------------------------------------

proc translateDateArithmetic*(sql: string): string =
  ## Convert DATE_ADD/DATE_SUB with INTERVAL to SQLite datetime() modifiers.
  var s = sql
  for fn in ["DATE_ADD", "DATE_SUB"]:
    let sign = if fn == "DATE_ADD": "+" else: "-"
    while true:
      let pos = s.toLowerAscii().find(fn.toLowerAscii() & "(")
      if pos < 0: break
      var depth = 0; var i = pos + fn.len
      while i < s.len:
        if s[i] == '(':
          inc depth
        elif s[i] == ')':
          dec depth
          if depth == 0:
            let inner   = s[pos + fn.len + 1 ..< i]
            let comIdx  = inner.find(',')
            if comIdx >= 0:
              let expr    = inner[0 ..< comIdx].strip()
              let intPart = inner[comIdx + 1 .. ^1].strip()
              let iWords  = intPart.splitWhitespace()
              if iWords.len >= 3 and iWords[0].toLowerAscii() == "interval":
                let modifier = sign & iWords[1] & " " & iWords[2].toLowerAscii()
                s = s[0 ..< pos] & "datetime(" & expr & ", '" & modifier & "')" & s[i + 1 .. ^1]
            break
        inc i
      if depth != 0: break
  result = s

# ---------------------------------------------------------------------------
# ON DUPLICATE KEY UPDATE → ON CONFLICT DO UPDATE SET
# ---------------------------------------------------------------------------

proc translateOnDupKey(sql: string): string =
  let low = sql.toLowerAscii()
  let idx = low.find(" on duplicate key update ")
  if idx < 0: return sql
  let before     = sql[0 ..< idx]
  let updatePart = sql[idx + 25 .. ^1].strip()   # everything after "ON DUPLICATE KEY UPDATE "
  # Replace VALUES(colname) → excluded.colname
  var assignments = updatePart
  block replaceValues:
    var r = ""
    var i = 0
    while i < assignments.len:
      let aLow = assignments.toLowerAscii()
      if aLow[i ..< min(i+7, aLow.len)] == "values(":
        let closeAt = assignments.find(')', i + 7)
        if closeAt >= 0:
          let colName = assignments[i + 7 ..< closeAt].strip()
                                                       .strip(chars = {'`','"','\''})
          r.add("excluded." & colName)
          i = closeAt + 1
          continue
      r.add(assignments[i])
      inc i
    assignments = r
  result = before & " ON CONFLICT DO UPDATE SET " & assignments

# ---------------------------------------------------------------------------
# GROUP_CONCAT — strip ORDER BY, convert SEPARATOR keyword
# ---------------------------------------------------------------------------

proc translateGroupConcat(sql: string): string =
  result = sql
  var searchFrom = 0
  while true:
    let low = result.toLowerAscii()
    # find group_concat( with word boundary
    var found = -1
    var i = searchFrom
    while i + 13 <= result.len:
      if low[i ..< i + 13] == "group_concat(" and
         (i == 0 or not (result[i-1] in {'a'..'z','A'..'Z','0'..'9','_'})):
        found = i; break
      inc i
    if found < 0: break

    let openAt  = found + 12  # index of '('
    var depth   = 1
    var j       = openAt + 1
    var orderAt = -1
    var sepAt   = -1
    while j < result.len and depth > 0:
      if result[j] == '(':
        inc depth
      elif result[j] == ')':
        dec depth
        if depth == 0: break
      if depth == 1:
        let rem = low[j ..< min(j + 11, low.len)]
        if rem.startsWith(" order by") and
           (j + 9 >= low.len or low[j+9] in {' ','\t','\n','('}):
          if orderAt < 0: orderAt = j
        elif rem.startsWith(" separator "):
          if sepAt < 0: sepAt = j
      inc j
    let closeAt = j

    if orderAt < 0 and sepAt < 0:
      searchFrom = closeAt + 1; continue

    # expr = content from openAt+1 to the first of orderAt/sepAt
    let exprEnd = if orderAt >= 0 and (sepAt < 0 or orderAt < sepAt): orderAt
                  elif sepAt >= 0: sepAt
                  else: closeAt
    let exprPart = result[openAt + 1 ..< exprEnd].strip()

    var sepVal = ""
    if sepAt >= 0:
      let afterKw = sepAt + 11   # len(" separator ") = 11
      sepVal = result[afterKw ..< closeAt].strip()

    let newInner = if sepVal != "": exprPart & ", " & sepVal else: exprPart
    result = result[0 ..< openAt + 1] & newInner & result[closeAt .. ^1]
    searchFrom = openAt + 1 + newInner.len + 1

# ---------------------------------------------------------------------------
# Identifier character helper (used by multiple procs below)
# ---------------------------------------------------------------------------

proc isIdent(c: char): bool = c in {'a'..'z','A'..'Z','0'..'9','_'}

proc transformSQL*(sql: string): string  # forward declaration

# ---------------------------------------------------------------------------
# CREATE VIEW
# ---------------------------------------------------------------------------

proc transformCreateView*(sql: string): string =
  ## Strip ALGORITHM/DEFINER/SQL SECURITY options, translate SELECT body.
  let low = sql.toLowerAscii()
  let viewIdx = low.find(" view ")
  if viewIdx < 0: return sql
  let orReplace = " or replace " in low[0 ..< viewIdx]
  var body = sql[viewIdx + 6 .. ^1].strip()   # everything after " VIEW "
  # Strip WITH [CASCADED|LOCAL] CHECK OPTION at end
  let bl = body.toLowerAscii()
  for sfx in ["with cascaded check option", "with local check option",
              "with check option"]:
    if bl.endsWith(sfx):
      body = body[0 ..< body.len - sfx.len].strip()
      break
  # Translate SELECT after AS
  let asIdx = body.toLowerAscii().find(" as ")
  if asIdx >= 0:
    let decl   = body[0 ..< asIdx + 4]
    let selSql = body[asIdx + 4 .. ^1].strip()
    body = decl & transformSQL(selSql)
  let prefix = if orReplace: "CREATE OR REPLACE VIEW "
               else: "CREATE VIEW IF NOT EXISTS "
  result = prefix & body

# ---------------------------------------------------------------------------
# CREATE TRIGGER — strip DEFINER, translate SIGNAL → RAISE
# ---------------------------------------------------------------------------

proc transformCreateTrigger*(sql: string): string =
  var s = sql
  let low = s.toLowerAscii()
  # Strip DEFINER = `user`@`host` (between CREATE and TRIGGER)
  let defIdx = low.find("definer")
  let trigIdx = low.find("trigger")
  if defIdx >= 0 and trigIdx > defIdx:
    s = s[0 ..< defIdx].strip() & " " & s[trigIdx .. ^1]
  # Translate SIGNAL SQLSTATE ... SET MESSAGE_TEXT = '...' → SELECT RAISE(ABORT,'...')
  var r = ""
  var i = 0
  let sl = s.toLowerAscii()
  while i < s.len:
    let rem = sl[i ..< min(i + 7, sl.len)]
    if rem == "signal " and (i == 0 or not isIdent(s[i-1])):
      let semiAt = s.find(';', i)
      let endAt  = if semiAt >= 0: semiAt else: s.len
      let sig    = s[i ..< endAt]
      let sigLow = sig.toLowerAscii()
      let msgIdx = sigLow.find("message_text")
      if msgIdx >= 0:
        let eqIdx = sig.find('=', msgIdx)
        if eqIdx >= 0:
          let q1 = sig.find('\'', eqIdx)
          if q1 >= 0:
            let q2 = sig.find('\'', q1 + 1)
            if q2 > q1:
              r.add("SELECT RAISE(ABORT, '" & sig[q1+1 ..< q2] & "')")
              i = endAt; continue
      r.add(s[i])
    else:
      r.add(s[i])
    inc i
  s = r
  # Translate NOW() in trigger bodies
  s = s.replace("NOW()", "datetime('now','localtime')")
  s = s.replace("now()", "datetime('now','localtime')")
  result = s

# ---------------------------------------------------------------------------
# FULLTEXT — strip from CREATE TABLE, return FTS5 companion SQL
# ---------------------------------------------------------------------------

proc splitColDefs*(inner: string): seq[string] =
  ## Split CREATE TABLE column list by top-level commas.
  var current = ""
  var depth = 0
  for ch in inner:
    if   ch == '(': inc depth; current.add(ch)
    elif ch == ')': dec depth; current.add(ch)
    elif ch == ',' and depth == 0:
      let t = current.strip()
      if t.len > 0: result.add(t)
      current = ""
    else: current.add(ch)
  let t = current.strip()
  if t.len > 0: result.add(t)

proc extractTableExtras*(tname, sql: string): tuple[clean: string, extras: seq[string]] =
  ## Extract KEY/INDEX/FULLTEXT clauses from CREATE TABLE body.
  ## Returns clean CREATE TABLE (only column + PRIMARY KEY defs) plus
  ## separate CREATE INDEX / FTS5 / trigger statements.
  let parenOpen  = sql.find('(')
  let parenClose = sql.rfind(')')
  if parenOpen < 0 or parenClose < 0:
    return (sql, @[])
  let tableDecl = sql[0 ..< parenOpen + 1]
  let inner     = sql[parenOpen + 1 ..< parenClose]
  let suffix    = sql[parenClose .. ^1]

  var ftsCols:   seq[string]
  var cleanCols: seq[string]
  var idxExtras: seq[string]   # CREATE INDEX statements (added after table creation)
  var idxCounter = 0

  for col in splitColDefs(inner):
    let cl = col.toLowerAscii().strip()

    if cl.startsWith("fulltext"):
      # FULLTEXT KEY/INDEX name (col1, col2) → FTS5
      let pOpen  = col.find('(')
      let pClose = col.rfind(')')
      if pOpen >= 0 and pClose > pOpen:
        for c in col[pOpen+1 ..< pClose].split(','):
          let cn = c.strip().strip(chars = {'`','"','\''})
          if cn.len > 0 and cn notin ftsCols: ftsCols.add(cn)

    elif cl.startsWith("unique key") or cl.startsWith("unique index"):
      # UNIQUE KEY name (cols) → CREATE UNIQUE INDEX
      let kwLen = if cl.startsWith("unique key"): 10 else: 12
      let after = col.strip()[kwLen .. ^1].strip()
      let pOpen = after.find('(')
      if pOpen >= 0:
        var idxName = after[0 ..< pOpen].strip().strip(chars = {'`','"','\''})
        if idxName.len == 0:
          inc idxCounter; idxName = "uq_" & tname & "_" & $idxCounter
        let colsPart = stripColPrefixes(after[pOpen .. ^1].strip(chars = {';'}))
        idxExtras.add("CREATE UNIQUE INDEX IF NOT EXISTS `" & idxName &
                      "` ON `" & tname & "` " & colsPart)

    elif cl.startsWith("key ") or cl.startsWith("index "):
      # KEY name (cols) / INDEX name (cols) → CREATE INDEX
      let kwLen = if cl.startsWith("key"): 3 else: 5
      let after = col.strip()[kwLen .. ^1].strip()
      let pOpen = after.find('(')
      if pOpen >= 0:
        var idxName = after[0 ..< pOpen].strip().strip(chars = {'`','"','\''})
        if idxName.len == 0:
          inc idxCounter; idxName = "idx_" & tname & "_" & $idxCounter
        let colsPart = stripColPrefixes(after[pOpen .. ^1].strip(chars = {';'}))
        idxExtras.add("CREATE INDEX IF NOT EXISTS `" & idxName &
                      "` ON `" & tname & "` " & colsPart)

    elif cl.startsWith("constraint"):
      # CONSTRAINT name UNIQUE/PRIMARY KEY/FOREIGN KEY (cols)
      let parts = col.strip().splitWhitespace()
      if parts.len >= 3:
        let ctype = parts[2].toLowerAscii()
        if ctype == "unique":
          let pOpen = col.find('(')
          let idxName = parts[1].strip(chars={'`','"','\''})
          if pOpen >= 0:
            let colsPart = stripColPrefixes(col[pOpen .. ^1].strip(chars = {';'}))
            idxExtras.add("CREATE UNIQUE INDEX IF NOT EXISTS `" & idxName &
                          "` ON `" & tname & "` " & colsPart)
        elif ctype == "primary":
          # Rewrite as bare "PRIMARY KEY (cols)"
          let pkAt = cl.find("primary")
          if pkAt >= 0: cleanCols.add(col[pkAt .. ^1].strip())
        else:
          cleanCols.add(col)  # FOREIGN KEY — SQLite supports inline
      else:
        cleanCols.add(col)

    else:
      # Regular column definition or PRIMARY KEY (cols) — keep as-is
      cleanCols.add(col)

  # Build the clean CREATE TABLE
  let cleanSql = tableDecl & "\n  " & cleanCols.join(",\n  ") & "\n" & suffix

  var extras: seq[string]

  # FTS5 virtual table + sync triggers
  if ftsCols.len > 0:
    let ftsName  = tname & "_fts"
    let colList  = ftsCols.join(", ")
    let insCols  = ftsCols.mapIt("new." & it).join(", ")
    let delCols  = ftsCols.mapIt("old." & it).join(", ")
    let colNames = ftsCols.join(", ")
    extras.add("CREATE VIRTUAL TABLE IF NOT EXISTS " & ftsName &
               " USING fts5(" & colList & ", content=" & tname &
               ", content_rowid=rowid)")
    extras.add("CREATE TRIGGER IF NOT EXISTS " & tname & "_fts_ai AFTER INSERT ON " &
               tname & " BEGIN INSERT INTO " & ftsName & "(rowid," & colNames &
               ") VALUES(new.rowid," & insCols & "); END")
    extras.add("CREATE TRIGGER IF NOT EXISTS " & tname & "_fts_ad AFTER DELETE ON " &
               tname & " BEGIN INSERT INTO " & ftsName & "(" & ftsName & ",rowid," &
               colNames & ") VALUES('delete',old.rowid," & delCols & "); END")
    extras.add("CREATE TRIGGER IF NOT EXISTS " & tname & "_fts_au AFTER UPDATE ON " &
               tname & " BEGIN INSERT INTO " & ftsName & "(" & ftsName & ",rowid," &
               colNames & ") VALUES('delete',old.rowid," & delCols & ");" &
               " INSERT INTO " & ftsName & "(rowid," & colNames & ") VALUES(new.rowid," &
               insCols & "); END")

  # Regular indexes (added after table is created)
  extras.add(idxExtras)
  result = (cleanSql, extras)

# Keep old name as alias for backward compat
proc extractFulltextSqls*(tname, sql: string): tuple[clean: string, extras: seq[string]] =
  extractTableExtras(tname, sql)

# ---------------------------------------------------------------------------
# ALTER TABLE — translate or no-op MySQL-only options
# ---------------------------------------------------------------------------

proc isWordChar2(c: char): bool = c in {'a'..'z','A'..'Z','0'..'9','_'}

proc translateAlterTable*(sql: string): tuple[kind: QueryKind, query: string] =
  let low  = sql.toLowerAscii()
  let toks = sql.splitWhitespace()
  if toks.len < 3:
    return (qkSQL, sql)
  let tname = toks[2].strip(chars = {'`','"','\''})

  # MODIFY COLUMN / CHANGE COLUMN  →  table reconstruction
  if " modify " in low or " change " in low:
    return (qkAlterModify, sql)

  # ADD [UNIQUE] INDEX / ADD [UNIQUE] KEY  →  CREATE [UNIQUE] INDEX
  for pat in [" add unique index ", " add unique key ",
              " add index ", " add key "]:
    let p = low.find(pat)
    if p < 0: continue
    let isUnique = "unique" in pat
    let after = sql[p + pat.len .. ^1].strip()
    let parenAt = after.find('(')
    if parenAt < 0: break
    let rawName = after[0 ..< parenAt].strip().strip(chars = {'`','"','\''})
    let idxName = if rawName.len > 0: rawName else: "idx_" & tname
    let colsPart = stripColPrefixes(after[parenAt .. ^1])
    let prefix = if isUnique: "CREATE UNIQUE INDEX IF NOT EXISTS "
                 else: "CREATE INDEX IF NOT EXISTS "
    return (qkSQL, prefix & idxName & " ON `" & tname & "` " & colsPart)

  # DROP INDEX / DROP KEY  →  DROP INDEX
  for pat in [" drop index ", " drop key "]:
    let p = low.find(pat)
    if p < 0: continue
    let after = sql[p + pat.len .. ^1].strip()
    let idxName = after.splitWhitespace()[0].strip(chars = {'`','"','\''})
    return (qkSQL, "DROP INDEX IF EXISTS `" & idxName & "`")

  # Table-option-only changes (ENGINE, CHARSET, COLLATE, etc.) → no-op
  let structuralKw = [" add ", " drop ", " rename "]
  var hasStructural = false
  for kw in structuralKw:
    if kw in low: hasStructural = true; break
  if not hasStructural:
    return (qkOK, "")

  # ADD COLUMN, RENAME TO, RENAME COLUMN, DROP COLUMN → pass to SQLite
  result = (qkSQL, sql)

# ---------------------------------------------------------------------------
# General DML/DQL transformer
# ---------------------------------------------------------------------------

proc transformSQL*(sql: string): string =
  var s = sql

  # MySQL string escapes → SQLite-compatible form.
  # MySQL allows \' \" \n \r \t \\ \0 inside string literals.
  # SQLite only supports '' for a literal single-quote; it ignores other backslash sequences.
  # We must convert BEFORE any other transform so subsequent passes see clean SQL.
  block mysqlStringEscapes:
    var r2 = ""
    var i = 0
    while i < s.len:
      if s[i] in {'\'', '"'}:
        let q = s[i]
        r2.add(q); inc i
        while i < s.len:
          if s[i] == '\\' and i + 1 < s.len:
            let nx = s[i + 1]
            case nx
            of '\'': r2.add("''");  i += 2  # \' → ''  (SQLite escape)
            of '"':  r2.add('"');   i += 2  # \" → "
            of 'n':  r2.add('\n');  i += 2  # \n → newline
            of 'r':  r2.add('\r');  i += 2  # \r → CR
            of 't':  r2.add('\t');  i += 2  # \t → tab
            of '\\': r2.add('\\'); i += 2  # \\ → \
            of '0':  r2.add('\0'); i += 2  # \0 → NUL
            else:
              # Unknown escape: keep backslash + char (conservative)
              r2.add(s[i]); r2.add(nx); i += 2
          elif s[i] == q:
            r2.add(q); inc i
            break
          else:
            r2.add(s[i]); inc i
      else:
        r2.add(s[i]); inc i
    s = r2

  # FROM dual → strip (SQLite has no dual table; SELECT exprs work without FROM)
  block fromDual:
    let sl = s.toLowerAscii()
    let di = sl.find(" from dual")
    if di >= 0:
      # Only strip if it's the actual FROM clause, not a subquery or alias
      let after = sl[di + 10 .. ^1].strip()
      if after.len == 0 or after[0] in {';', ' ', '\t', '\n'} or
         after.startsWith("where") or after.startsWith("limit") or
         after.startsWith("order") or after.startsWith("group"):
        s = s[0 ..< di] & (if after.len > 0: " " & s[di + 10 .. ^1].strip() else: "")

  # INSERT [OR IGNORE] INTO t SET col=val → INSERT INTO t (cols) VALUES (vals)
  block insertSet:
    let sl = s.toLowerAscii()
    if (sl.startsWith("insert") or sl.startsWith("replace")) and
       " set " in sl and " values" notin sl and " select " notin sl:
      let intoIdx = sl.find(" into ")
      let setIdx  = sl.find(" set ")
      if intoIdx >= 0 and setIdx > intoIdx:
        var depth = 0
        for k in 0 ..< setIdx:
          if sl[k] == '(': inc depth elif sl[k] == ')': dec depth
        if depth == 0:
          let prefix    = s[0 ..< setIdx]
          let setClause = s[setIdx + 5 .. ^1].strip()
          var cols, vals: seq[string]
          var i = 0
          while i < setClause.len:
            while i < setClause.len and setClause[i] in {' ','\t','\n'}: inc i
            if i >= setClause.len: break
            var col = ""
            if setClause[i] == '`':
              inc i
              while i < setClause.len and setClause[i] != '`': col.add(setClause[i]); inc i
              if i < setClause.len: inc i
            else:
              while i < setClause.len and setClause[i] notin {'=', ' ', '\t'}: col.add(setClause[i]); inc i
            while i < setClause.len and setClause[i] in {' ','\t'}: inc i
            if i < setClause.len and setClause[i] == '=': inc i
            while i < setClause.len and setClause[i] in {' ','\t'}: inc i
            var val = ""; var vd = 0; var inQ = false; var qCh = '\0'
            while i < setClause.len:
              let ch = setClause[i]
              if inQ:
                val.add(ch); if ch == qCh: inQ = false
              elif ch in {'\'', '"'}: inQ = true; qCh = ch; val.add(ch)
              elif ch == '(': inc vd; val.add(ch)
              elif ch == ')':
                if vd == 0: break
                dec vd; val.add(ch)
              elif ch == ',' and vd == 0: inc i; break
              else: val.add(ch)
              inc i
            if col.len > 0:
              cols.add("`" & col & "`")
              vals.add(val.strip())
          if cols.len > 0:
            s = prefix & " (" & cols.join(", ") & ") VALUES (" & vals.join(", ") & ")"

  # INSERT IGNORE → INSERT OR IGNORE
  s = s.replace("INSERT IGNORE ", "INSERT OR IGNORE ")
  s = s.replace("insert ignore ", "INSERT OR IGNORE ")

  # ON DUPLICATE KEY UPDATE → ON CONFLICT DO UPDATE SET (SQLite 3.24+)
  if " on duplicate key update " in s.toLowerAscii():
    s = translateOnDupKey(s)

  # MySQL function aliases
  for pair in [
    ("NOW()",          "datetime('now','localtime')"),
    ("SYSDATE()",      "datetime('now','localtime')"),
    ("CURDATE()",      "date('now','localtime')"),
    ("CURTIME()",      "time('now','localtime')"),
    ("CURRENT_DATE()", "date('now','localtime')"),
    ("CURRENT_TIME()", "time('now','localtime')"),
    ("UNIX_TIMESTAMP()", "strftime('%s','now')"),
    ("START TRANSACTION READ ONLY",  "BEGIN"),
    ("START TRANSACTION READ WRITE", "BEGIN"),
    ("START TRANSACTION",            "BEGIN"),
    ("SCHEMA()",       "DATABASE()"),
  ]:
    s = s.replace(pair[0], pair[1])
    s = s.replace(pair[0].toLowerAscii(), pair[1])

  # ISNULL(x) → handled by SQLite natively (it has ISNULL as alias for IS NULL check)
  # No translation needed — SQLite accepts ISNULL(x) returning 1/0

  # NOW(n) with optional precision argument → datetime('now','localtime')
  block nowFix:
    var result2 = ""
    var i = 0
    let sl = s.toLowerAscii()
    while i < s.len:
      if i + 4 <= s.len and sl[i ..< i + 4] == "now(" and
         (i == 0 or not isIdent(s[i-1])):
        var j = i + 3; var depth = 1
        while j < s.len and depth > 0:
          if s[j] == '(': inc depth
          elif s[j] == ')': dec depth
          inc j
        result2.add("datetime('now','localtime')")
        i = j
      else:
        result2.add(s[i]); inc i
    s = result2

  # CONVERT(expr USING charset) → expr
  # CONVERT(expr, TYPE)         → CAST(expr AS type)
  block convertFix:
    var result2 = ""
    var i = 0
    let sLow = s.toLowerAscii()
    while i < s.len:
      if i + 8 <= s.len and sLow[i ..< i + 8] == "convert(" and
         (i == 0 or not isIdent(s[i-1])):
        var depth = 1; var j = i + 8
        var usingAt = -1; var commaAt = -1
        while j < s.len:
          if s[j] == '(': inc depth
          elif s[j] == ')':
            dec depth
            if depth == 0: break
          elif depth == 1:
            if sLow[j ..< min(j+6, s.len)] == " using": usingAt = j
            elif s[j] == ',' and commaAt < 0: commaAt = j
          inc j
        if usingAt >= 0:
          # CONVERT(expr USING charset) → just expr
          result2.add(s[i + 8 ..< usingAt].strip())
          i = j + 1; continue
        elif commaAt >= 0:
          # CONVERT(expr, TYPE) → CAST(expr AS sqliteType)
          let expr    = s[i + 8 ..< commaAt].strip()
          let typeRaw = s[commaAt + 1 ..< j].strip().toUpperAscii()
                                             .strip(chars = {'`','"','\'',' '})
          let sqlType = case typeRaw
            of "SIGNED","UNSIGNED","SIGNED INTEGER","UNSIGNED INTEGER","INT": "INTEGER"
            of "DECIMAL","FLOAT","DOUBLE","NUMERIC":  "REAL"
            of "CHAR","NCHAR","VARCHAR","CHARACTER":  "TEXT"
            of "BINARY","VARBINARY":                  "BLOB"
            of "DATE","DATETIME","TIME","TIMESTAMP":  "TEXT"
            else: "TEXT"
          result2.add("CAST(" & expr & " AS " & sqlType & ")")
          i = j + 1; continue
      result2.add(s[i]); inc i
    s = result2

  # IF(cond, a, b) → CASE WHEN cond THEN a ELSE b END
  block ifTranslate:
    var result2 = ""
    var i = 0
    let sLow = s.toLowerAscii()
    while i < s.len:
      # Match IF( with word boundary before
      if i + 3 <= s.len and sLow[i ..< i + 3] == "if(" and
         (i == 0 or not (s[i-1] in {'a'..'z','A'..'Z','0'..'9','_'})):
        var depth = 1; var j = i + 3
        var commas: seq[int]
        while j < s.len and depth > 0:
          if s[j] == '(':
            inc depth
          elif s[j] == ')':
            dec depth
            if depth == 0: break
          elif s[j] == ',' and depth == 1:
            commas.add(j)
          inc j
        if commas.len >= 2:
          let cond = s[i + 3 ..< commas[0]].strip()
          let va   = s[commas[0]+1 ..< commas[1]].strip()
          let vb   = s[commas[1]+1 ..< j].strip()
          result2.add("CASE WHEN " & cond & " THEN " & va & " ELSE " & vb & " END")
          i = j + 1; continue
      result2.add(s[i]); inc i
    s = result2

  # TRUNCATE TABLE → DELETE FROM
  let trPos = s.toLowerAscii().find("truncate table")
  if trPos >= 0:
    s = "DELETE FROM" & s[trPos + "truncate table".len .. ^1]

  # GROUP_CONCAT ORDER BY / SEPARATOR normalisation
  if "group_concat" in s.toLowerAscii():
    s = translateGroupConcat(s)

  # DATE_ADD/DATE_SUB
  s = translateDateArithmetic(s)

  # CAST type normalization (MySQL types → SQLite types)
  for pair in [
    ("AS SIGNED INTEGER", "AS INTEGER"), ("AS UNSIGNED INTEGER", "AS INTEGER"),
    ("AS SIGNED",         "AS INTEGER"), ("AS UNSIGNED",         "AS INTEGER"),
    ("AS DATETIME",       "AS TEXT"),    ("AS DATE",             "AS TEXT"),
    ("AS NCHAR",          "AS TEXT"),    ("AS JSON",             "AS TEXT"),
  ]:
    s = replaceCI(s, pair[0], pair[1])
  # CAST(x AS CHAR(n)) / CAST(x AS DECIMAL(m,n)) → strip size spec
  for kw in ["CHAR", "DECIMAL", "NUMERIC"]:
    while true:
      let p = s.toLowerAscii().find("as " & kw.toLowerAscii() & "(")
      if p < 0: break
      let close = s.find(')', p + 3 + kw.len + 1)
      if close < 0: break
      s = s[0 ..< p] & (if kw == "CHAR": "AS TEXT" else: "AS REAL") & s[close + 1 .. ^1]
  s = replaceCI(s, "AS CHAR", "AS TEXT")
  s = replaceCI(s, "AS DECIMAL", "AS REAL")
  s = replaceCI(s, "AS NUMERIC", "AS REAL")

  # EXTRACT(unit FROM expr) → unit(expr)
  block extractTranslate:
    var result2 = ""
    var i = 0
    let sl = s.toLowerAscii()
    while i < s.len:
      if i + 8 <= s.len and sl[i ..< i + 8] == "extract(" and
         (i == 0 or not isIdent(s[i-1])):
        var j = i + 8
        # Read unit
        while j < s.len and s[j] == ' ': inc j
        let unitStart = j
        while j < s.len and isIdent(s[j]): inc j
        let unit = s[unitStart ..< j].toUpperAscii()
        # Skip FROM
        while j < s.len and s[j] == ' ': inc j
        if sl[j ..< min(j+5, sl.len)] == "from ":
          j += 5
          # Extract expr until matching closing paren (depth started at 1 from EXTRACT()
          var depth = 1; var exprStart = j
          while j < s.len and depth > 0:
            if   s[j] == '(': inc depth
            elif s[j] == ')': dec depth
            if depth > 0: inc j else: discard
          let expr = s[exprStart ..< j]
          result2.add(unit & "(" & expr & ")")
          i = j + 1; continue
      result2.add(s[i]); inc i
    s = result2

  # Strip MySQL query hints that SQLite doesn't understand
  for hint in ["SQL_NO_CACHE", "SQL_CACHE", "STRAIGHT_JOIN",
               "HIGH_PRIORITY", "LOW_PRIORITY"]:
    s = removeWord(s, hint)

  # INSERT DELAYED → INSERT
  s = replaceCI(s, "INSERT DELAYED ", "INSERT ")

  # JSON aggregate function aliases
  s = replaceCI(s, "JSON_ARRAYAGG(",  "json_group_array(")
  s = replaceCI(s, "JSON_OBJECTAGG(", "json_group_object(")

  # MySQL JSON shorthand operators (for SQLite < 3.38 that lacks -> / ->> natively)
  # col->>'$.path' → JSON_UNQUOTE(json_extract(col, '$.path'))
  # col->'$.path'  → json_extract(col, '$.path')
  # Process ->> before -> to avoid partial match
  block jsonOps:
    var r2 = ""
    var i = 0
    while i < s.len:
      # Skip string literals verbatim — don't transform -> inside quoted content
      if s[i] in {'\'', '"'}:
        let q = s[i]
        r2.add(q); inc i
        while i < s.len:
          if s[i] == q:
            r2.add(q); inc i
            # '' or "" = escaped quote inside string — keep scanning
            if i < s.len and s[i] == q: r2.add(q); inc i
            else: break
          else:
            r2.add(s[i]); inc i
        continue
      # Look for ->> first (unquoting extract)
      if i + 3 < s.len and s[i] == '-' and s[i+1] == '>' and s[i+2] == '>':
        # Find the quoted path argument after ->>
        var j = i + 3
        while j < s.len and s[j] in {' ', '\t'}: inc j
        if j < s.len and s[j] == '\'':
          let pathStart = j; inc j
          while j < s.len and s[j] != '\'': inc j
          if j < s.len:
            let path = s[pathStart .. j]
            # Rewrite as json_extract(..., path) - unquoted return
            # Find the left operand in r2
            let opStart = r2.rfind(' ') + 1
            let col = r2[opStart .. ^1]
            r2 = r2[0 ..< opStart] & "json_unquote(json_extract(" & col & ", " & path & "'))"
            i = j + 1; continue
      # Look for -> (quoting extract)
      elif i + 2 < s.len and s[i] == '-' and s[i+1] == '>' and s[i+2] != '>':
        var j = i + 2
        while j < s.len and s[j] in {' ', '\t'}: inc j
        if j < s.len and s[j] == '\'':
          let pathStart = j; inc j
          while j < s.len and s[j] != '\'': inc j
          if j < s.len:
            let path = s[pathStart .. j]
            let opStart = r2.rfind(' ') + 1
            let col = r2[opStart .. ^1]
            r2 = r2[0 ..< opStart] & "json_extract(" & col & ", " & path & "')"
            i = j + 1; continue
      r2.add(s[i]); inc i
    s = r2

  # MySQL JSON function name aliases (functions not in SQLite's json1 extension)
  s = replaceCI(s, "JSON_MERGE_PATCH(",   "JSON_MERGE_PATCH(")  # keep — handled by custom func
  s = replaceCI(s, "JSON_ARRAY_APPEND(",  "json_insert(")

  # SELECT ... INTO OUTFILE/DUMPFILE — strip the INTO clause
  block stripIntoFile:
    let sl = s.toLowerAscii()
    for kw in [" into outfile ", " into dumpfile "]:
      let p = sl.find(kw)
      if p >= 0:
        # Remove from INTO to end (or next clause keyword)
        s = s[0 ..< p]
        break

  # MySQL LIKE backslash escaping: \_  →  _   and  \%  →  %
  # MySQL uses \ as default LIKE escape; SQLite LIKE has no escape by default.
  # Only unescape inside LIKE string literals that don't already have ESCAPE clause.
  block likeUnescape:
    var r2 = ""
    var i = 0
    let sl2 = s.toLowerAscii()
    while i < s.len:
      # Find " like " (with spaces/parens before the literal)
      if i + 5 <= sl2.len and sl2[i ..< i + 5] == "like " and
         (i == 0 or not isIdent(s[i-1])):
        r2.add(s[i ..< i + 5]); i += 5
        # Skip whitespace
        while i < s.len and s[i] in {' ', '\t'}: r2.add(s[i]); inc i
        if i < s.len and s[i] in {'\'', '"'}:
          let q = s[i]
          r2.add(q); inc i
          # Collect the LIKE string, unescaping \_ and \%
          while i < s.len and s[i] != q:
            if s[i] == '\\' and i + 1 < s.len and s[i+1] in {'_', '%'}:
              # Drop the backslash; keep the underscore/percent
              inc i
              r2.add(s[i]); inc i
            elif s[i] == '\\' and i + 1 < s.len and s[i+1] == '\\':
              # Double backslash → single backslash
              r2.add('\\'); i += 2
            else:
              r2.add(s[i]); inc i
          if i < s.len: r2.add(q); inc i
          # If followed by ESCAPE clause, leave as-is (already consumed)
          continue
      r2.add(s[i]); inc i
    s = r2

  # Strip SELECT locking clauses unsupported by SQLite
  let forUpdatePos = s.toLowerAscii().rfind(" for update")
  if forUpdatePos >= 0:
    s = s[0 ..< forUpdatePos]
  let lockSharePos = s.toLowerAscii().rfind(" lock in share mode")
  if lockSharePos >= 0:
    s = s[0 ..< lockSharePos]
  let forSharePos = s.toLowerAscii().rfind(" for share")
  if forSharePos >= 0:
    s = s[0 ..< forSharePos]

  # Strip PROCEDURE ANALYSE() / PROCEDURE ANALYZE()
  let procIdx = s.toLowerAscii().rfind(" procedure ")
  if procIdx >= 0:
    let after = s[procIdx + 1 .. ^1].toLowerAscii()
    if after.startsWith("procedure analys"):
      s = s[0 ..< procIdx]

  result = s

# ---------------------------------------------------------------------------
# Main entry point
# ---------------------------------------------------------------------------

proc translate*(rawSql: string): TranslatedQuery =
  let sql    = rawSql.strip().strip(chars = {';'})
  let low    = sql.toLowerAscii()
  let tokens = words(low)

  if tokens.len == 0:
    return TranslatedQuery(kind: qkOK)

  # --- SET (capture @user vars inline; autocommit handled in connection.nim) ---
  if tokens[0] == "set":
    return TranslatedQuery(kind: qkOK, sql: sql)   # pass raw sql so connection can parse @vars

  # --- PREPARE name FROM 'sql' ---
  if tokens[0] == "prepare" and tokens.len >= 4 and tokens[2] == "from":
    let rawTokens = sql.splitWhitespace()
    let name = rawTokens[1].stripBackticks()
    # Extract quoted SQL after FROM
    let fromIdx = low.find(" from ")
    var stmtSql = sql[fromIdx + 6 .. ^1].strip()
    # Strip outer quotes
    if stmtSql.len >= 2 and stmtSql[0] in {'\'', '"'} and stmtSql[^1] == stmtSql[0]:
      stmtSql = stmtSql[1 ..< stmtSql.len - 1]
    return TranslatedQuery(kind: qkPrepareStmt, table: name, sql: stmtSql)

  # --- EXECUTE name [USING @v, ...] ---
  if tokens[0] == "execute" and tokens.len >= 2:
    let rawTokens = sql.splitWhitespace()
    let name = rawTokens[1].stripBackticks()
    let usingIdx = low.find(" using ")
    let usingPart = if usingIdx >= 0: sql[usingIdx + 7 .. ^1].strip() else: ""
    return TranslatedQuery(kind: qkExecuteStmt, table: name, sql: usingPart)

  # --- DEALLOCATE PREPARE / DROP PREPARE ---
  if (tokens[0] == "deallocate" and tokens.len >= 3 and tokens[1] == "prepare") or
     (tokens[0] == "drop"       and tokens.len >= 3 and tokens[1] == "prepare"):
    let rawTokens = sql.splitWhitespace()
    let name = rawTokens[2].stripBackticks()
    return TranslatedQuery(kind: qkDeallocateStmt, table: name)

  # --- USE db ---
  if tokens[0] == "use" and tokens.len >= 2:
    let db = sql.splitWhitespace()[1].stripBackticks()
    return TranslatedQuery(kind: qkUseDb, table: db)

  # --- LOCK / UNLOCK TABLES ---
  if tokens[0] in ["lock", "unlock"] and tokens.len >= 2 and tokens[1] == "tables":
    return TranslatedQuery(kind: qkOK)

  # --- FLUSH ---
  if tokens[0] == "flush":
    return TranslatedQuery(kind: qkOK)

  # --- SHOW ---
  if tokens[0] == "show":
    if tokens.len < 2: return TranslatedQuery(kind: qkOK)
    let t1 = tokens[1]
    let t2 = if tokens.len > 2: tokens[2] else: ""
    let t3 = if tokens.len > 3: tokens[3] else: ""

    # SHOW DATABASES / SCHEMAS
    if t1 in ["databases", "schemas"]:
      return TranslatedQuery(kind: qkShowDatabases)

    # SHOW TABLES / SHOW FULL TABLES [FROM/IN db] [LIKE/WHERE ...]
    if t1 == "tables" or (t1 == "open" and t2 == "tables"):
      var pat = ""
      let likeIdx = low.find(" like ")
      if likeIdx >= 0:
        pat = sql[likeIdx + 6 .. ^1].strip().strip(chars = {'\'', '"'})
      return TranslatedQuery(kind: qkShowTables, param: pat)
    if t1 == "full" and t2 == "tables":
      var pat = ""
      let likeIdx = low.find(" like ")
      if likeIdx >= 0:
        pat = sql[likeIdx + 6 .. ^1].strip().strip(chars = {'\'', '"'})
      return TranslatedQuery(kind: qkShowTables, param: if pat.len > 0: "full:" & pat else: "full")

    # SHOW TABLE STATUS [FROM/IN db] [LIKE 'pattern']
    if t1 == "table" and t2 == "status":
      var pattern = ""
      let likeIdx = low.find(" like ")
      if likeIdx >= 0:
        pattern = sql[likeIdx + 6 .. ^1].strip().strip(chars = {'\'', '"', '%'})
      return TranslatedQuery(kind: qkShowTableStatus, param: pattern)

    # SHOW COLUMNS FROM table / SHOW FULL COLUMNS FROM table
    if t1 == "columns" and t2 == "from":
      return TranslatedQuery(kind: qkShowColumns, table: extractIdent(sql))
    if t1 == "full" and t2 == "columns" and t3 == "from":
      return TranslatedQuery(kind: qkShowColumns, table: extractIdent(sql), param: "full")

    # SHOW INDEX FROM / SHOW KEYS FROM / SHOW INDEXES FROM
    if (t1 in ["index", "indexes", "keys"]) and t2 == "from":
      return TranslatedQuery(kind: qkShowIndex, table: extractIdent(sql))

    # SHOW CREATE TABLE
    if t1 == "create" and t2 == "table":
      let tbl = if tokens.len > 3: tokens[3].stripBackticks() else: ""
      return TranslatedQuery(kind: qkShowCreateTable, table: tbl)

    # SHOW CREATE VIEW
    if t1 == "create" and t2 == "view":
      let tbl = if tokens.len > 3: tokens[3].stripBackticks() else: ""
      return TranslatedQuery(kind: qkShowCreateTable, table: tbl, param: "view")

    # SHOW CREATE DATABASE / SCHEMA
    if t1 == "create" and t2 in ["database", "schema"]:
      return TranslatedQuery(kind: qkOK)

    # SHOW VARIABLES [LIKE ...]
    if t1 == "variables" or (t1 in ["global","session"] and t2 == "variables"):
      var pattern = "%"
      let likeIdx = low.find("like")
      if likeIdx >= 0:
        let rest = sql[likeIdx + 4 .. ^1].strip().strip(chars = {'\'', '"', '%'})
        pattern = rest
      return TranslatedQuery(kind: qkShowVariables, param: pattern)

    # SHOW STATUS
    if t1 == "status" or (t1 in ["global","session"] and t2 == "status"):
      return TranslatedQuery(kind: qkShowStatus)

    # SHOW WARNINGS / ERRORS
    if t1 in ["warnings", "errors"]:
      return TranslatedQuery(kind: qkShowWarnings)

    # SHOW PROCEDURE STATUS / SHOW FUNCTION STATUS
    if t1 in ["procedure", "function"] and t2 == "status":
      return TranslatedQuery(kind: qkShowProcedures)

    # SHOW COLLATION
    if t1 == "collation":
      return TranslatedQuery(kind: qkShowCollation)

    # SHOW CHARACTER SET / SHOW CHARSET
    if t1 in ["character", "charset"]:
      return TranslatedQuery(kind: qkShowCharset)

    # SHOW ENGINES / SHOW STORAGE ENGINES
    if t1 in ["engines", "storage"] or (t1 == "storage" and t2 == "engines"):
      return TranslatedQuery(kind: qkShowEngines)

    # SHOW GRANTS
    if t1 == "grants":
      return TranslatedQuery(kind: qkShowGrants)

    # SHOW TRIGGERS
    if t1 == "triggers":
      return TranslatedQuery(kind: qkShowTriggers)

    # SHOW CREATE PROCEDURE / FUNCTION
    if t1 == "create" and t2 in ["procedure", "function"]:
      let name = if tokens.len > 3: tokens[3].stripBackticks() else: ""
      return TranslatedQuery(kind: qkShowCreateProc, table: name)

    # SHOW CREATE TRIGGER
    if t1 == "create" and t2 == "trigger":
      let trig = if tokens.len > 3: tokens[3].stripBackticks() else: ""
      return TranslatedQuery(kind: qkShowCreateTrigger, table: trig)

    # SHOW PROCESSLIST
    if t1 in ["processlist", "full"] and (t1 == "processlist" or t2 == "processlist"):
      return TranslatedQuery(kind: qkShowProcesslist)

    # SHOW PLUGINS / SHOW MASTER STATUS / etc. → empty OK
    return TranslatedQuery(kind: qkOK)

  # --- CREATE PROCEDURE ---
  if tokens[0] == "create" and tokens.len >= 2 and tokens[1] == "procedure":
    return TranslatedQuery(kind: qkCreateProc, sql: sql)

  # --- CREATE DATABASE / SCHEMA ---
  if tokens[0] == "create" and tokens.len >= 2 and tokens[1] in ["database", "schema"]:
    return TranslatedQuery(kind: qkOK)

  # --- DROP PROCEDURE ---
  if tokens[0] == "drop" and tokens.len >= 2 and tokens[1] == "procedure":
    return TranslatedQuery(kind: qkDropProc, sql: sql)

  # --- DROP DATABASE / SCHEMA / FUNCTION / EVENT ---
  if tokens[0] == "drop" and tokens.len >= 2 and
     tokens[1] in ["database", "schema", "function", "event"]:
    return TranslatedQuery(kind: qkOK)

  # --- CALL ---
  if tokens[0] == "call":
    return TranslatedQuery(kind: qkCallProc, sql: sql)

  # --- DESCRIBE / DESC ---
  if tokens[0] in ["describe", "desc"] and tokens.len >= 2:
    let raw = sql.splitWhitespace()
    return TranslatedQuery(kind: qkShowColumns,
                           table: raw[1].stripBackticks())

  # --- SELECT @@var (fake system variables) ---
  if tokens[0] == "select" and low.contains("@@"):
    return TranslatedQuery(kind: qkSelectVars, sql: sql)

  # --- SELECT without FROM → run through SQLite so custom functions work ---
  # (SELECT 1, SELECT DATE_FORMAT(...), SELECT VERSION(), etc.)
  if tokens[0] == "select" and not low.contains(" from "):
    return TranslatedQuery(kind: qkSQL, sql: sql)

  # --- ALTER TABLE ---
  if tokens[0] == "alter" and tokens.len >= 3 and tokens[1] == "table":
    let (kind, xlated) = translateAlterTable(sql)
    return TranslatedQuery(kind: kind, sql: xlated)

  # --- CREATE VIEW ---
  if tokens[0] == "create" and tokens.len >= 2 and
     (tokens[1] == "view" or
      (tokens[1] in ["or","algorithm","definer","sql"] and "view" in tokens)):
    return TranslatedQuery(kind: qkSQL, sql: transformCreateView(sql))

  # --- DROP VIEW ---
  if tokens[0] == "drop" and tokens.len >= 2 and tokens[1] == "view":
    return TranslatedQuery(kind: qkSQL, sql: sql)   # SQLite supports natively

  # --- CREATE TRIGGER ---
  if tokens[0] == "create" and tokens.len >= 2 and
     (tokens[1] == "trigger" or
      (tokens[1] in ["definer","temporary"] and "trigger" in tokens)):
    return TranslatedQuery(kind: qkSQL, sql: transformCreateTrigger(sql))

  # --- DROP TRIGGER ---
  if tokens[0] == "drop" and tokens.len >= 2 and tokens[1] == "trigger":
    return TranslatedQuery(kind: qkSQL, sql: sql)   # SQLite supports natively

  # --- CREATE TABLE (FULLTEXT-aware) ---
  if tokens[0] == "create" and tokens.len >= 2 and
     (tokens[1] == "table" or
      (tokens[1] == "temporary" and tokens.len > 2 and tokens[2] == "table")):
    let tname = if tokens[1] == "table": tokens[2] else: tokens[3]
    let cleanTname = tname.strip(chars = {'`','"','\''})

    # CREATE TABLE name LIKE other — copy schema
    let likePos = low.find(" like ")
    if likePos >= 0:
      let otherRaw = sql[likePos + 6 .. ^1].strip()
      let other = otherRaw.strip(chars = {'`','"','\'',';',' '})
      return TranslatedQuery(kind: qkCreateTableLike, table: cleanTname, param: other)

    let xlated = transformCreateTable(sql)
    let (cleanSql, extras) = extractTableExtras(cleanTname, xlated)
    return TranslatedQuery(kind: qkSQL, sql: cleanSql, extraSql: extras)

  # --- DROP TABLE [IF EXISTS] t1, t2, t3 → split ---
  if tokens[0] == "drop" and tokens.len >= 2 and tokens[1] == "table":
    if ',' in sql:
      let ifExists = "if exists" in low
      var start = low.find("table") + 5
      if ifExists:
        let exIdx = low.find("exists")
        if exIdx > 0: start = exIdx + 6
      let tableList = sql[start .. ^1].strip()
      let tables = tableList.split(',')
      if tables.len > 1:
        let pfx = if ifExists: "DROP TABLE IF EXISTS " else: "DROP TABLE "
        let stmts = tables.mapIt(pfx & it.strip().strip(chars = {';', ' '}))
        return TranslatedQuery(kind: qkSQL, sql: stmts[0], extraSql: stmts[1 .. ^1])
    return TranslatedQuery(kind: qkSQL, sql: sql)

  # --- CREATE [UNIQUE] INDEX — strip column length prefixes ---
  if tokens[0] == "create" and tokens.len >= 2 and
     (tokens[1] == "index" or (tokens[1] == "unique" and tokens.len > 2 and tokens[2] == "index")):
    return TranslatedQuery(kind: qkSQL, sql: stripColPrefixes(transformSQL(sql)))

  # --- Multi-table UPDATE → not supported, skip ---
  if tokens[0] == "update" and tokens.len >= 3 and
     tokens[2] in ["join","inner","left","right","cross","straight_join"]:
    # Multi-table UPDATE: SQLite doesn't support this syntax.
    # Log and return OK to avoid crashing the app; data won't be changed.
    return TranslatedQuery(kind: qkOK)

  # --- Multi-table DELETE: DELETE a,b FROM ... (comma-separated aliases) → OK ---
  # e.g. DELETE a, b FROM wp_options a, wp_options b WHERE ...
  # SQLite doesn't support this; return OK (transient cleanup is non-critical).
  if tokens[0] == "delete" and tokens.len >= 3 and tokens[1] != "from":
    let fromIdx2 = low.find(" from ")
    if fromIdx2 >= 0 and "," in low[0 ..< fromIdx2]:
      return TranslatedQuery(kind: qkOK)

  # --- Multi-table DELETE: DELETE t1 FROM t1 JOIN t2 → correlated subquery ---
  if tokens[0] == "delete" and tokens.len >= 3 and
     tokens[1] != "from" and tokens[2] == "from":
    let tname   = tokens[1].stripBackticks()
    let fromIdx = low.find(" from ")
    if fromIdx >= 0:
      let rest = sql[fromIdx + 6 .. ^1].strip()
      return TranslatedQuery(kind: qkSQL,
        sql: "DELETE FROM `" & tname & "` WHERE rowid IN " &
             "(SELECT `" & tname & "`.rowid FROM " & rest & ")")

  # --- RENAME TABLE t1 TO t2 [, t3 TO t4, ...] ---
  if tokens[0] == "rename" and tokens.len >= 2 and tokens[1] == "table":
    # Collect pairs: t1 TO t2, t3 TO t4 ...
    let raw = sql.splitWhitespace()
    var stmts: seq[string]
    var i = 2
    while i + 2 < raw.len:
      let t1 = raw[i].stripBackticks()
      # raw[i+1] should be "TO" / "to"
      let t2 = raw[i + 2].stripBackticks()
      stmts.add("ALTER TABLE `" & t1 & "` RENAME TO `" & t2 & "`")
      i += 3
      if i < raw.len and raw[i] == ",": inc i
    if stmts.len == 1:
      return TranslatedQuery(kind: qkSQL, sql: stmts[0])
    elif stmts.len > 1:
      return TranslatedQuery(kind: qkSQL, sql: stmts[0], extraSql: stmts[1 .. ^1])
    return TranslatedQuery(kind: qkOK)

  # --- CREATE DATABASE / SCHEMA → OK (SQLite is single-file, no real DBs) ---
  if tokens[0] in ["create", "drop"] and tokens.len >= 2 and
     tokens[1] in ["database", "schema"]:
    return TranslatedQuery(kind: qkOK)

  # --- ALTER DATABASE / SCHEMA → OK ---
  if tokens[0] == "alter" and tokens.len >= 2 and tokens[1] in ["database", "schema"]:
    return TranslatedQuery(kind: qkOK)

  # --- RENAME COLUMN (SQLite 3.25+ supports this, pass through as ALTER TABLE) ---
  # Already handled by SQLite; just ensure it passes to qkSQL below.

  # --- LOAD DATA [LOCAL] INFILE ---
  if tokens[0] == "load" and tokens.len >= 2 and tokens[1] == "data":
    return TranslatedQuery(kind: qkOK)

  # --- SELECT INTO OUTFILE / DUMPFILE (already stripped in transformSQL) ---

  # --- Everything else ---
  return TranslatedQuery(kind: qkSQL, sql: transformSQL(sql))
