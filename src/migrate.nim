## Import / Export between SQLite and MySQL.
## Build with -d:withMysql to enable MySQL import/export.
## Plain SQL dump/restore always available without extra deps.
import db_connector/db_sqlite
import std/[strutils, uri, logging]
import ./backend
import ./translator

when defined(withMysql):
  import db_connector/db_mysql
  import std/re

# ---------------------------------------------------------------------------
# URI parser
# ---------------------------------------------------------------------------

type
  MysqlConn* = object
    host*:   string
    port*:   int
    user*:   string
    pass*:   string
    dbname*: string

proc parseMysqlUri*(raw: string): MysqlConn =
  result.port = 3306
  let u = parseUri(raw)
  result.host   = u.hostname
  result.user   = u.username
  result.pass   = u.password
  result.dbname = u.path.strip(chars = {'/'})
  if u.port != "": result.port = parseInt(u.port)

# ---------------------------------------------------------------------------
# Dump SQLite → plain SQL file
# ---------------------------------------------------------------------------

proc dumpToSql*(b: Backend, outFile: string) =
  var f = open(outFile, fmWrite)
  defer: f.close()
  f.writeLine("-- mysqlite dump")
  f.writeLine("PRAGMA foreign_keys=OFF;")
  f.writeLine("BEGIN;")
  for row in b.db.rows(sql"SELECT sql FROM sqlite_master WHERE type='table' AND sql IS NOT NULL ORDER BY name"):
    f.writeLine(row[0] & ";")
  for tbl in b.tableList():
    for row in b.db.rows(db_sqlite.sql("SELECT * FROM \"" & tbl & "\"")):
      var vals: seq[string]
      for v in row:
        if v == "": vals.add("NULL")
        else: vals.add("'" & v.replace("'", "''") & "'")
      f.writeLine("INSERT INTO \"" & tbl & "\" VALUES(" & vals.join(",") & ");")
  f.writeLine("COMMIT;")
  info "Exported SQLite → " & outFile

# ---------------------------------------------------------------------------
# Load SQL dump → SQLite
# ---------------------------------------------------------------------------

proc splitSql(content: string): seq[string] =
  ## Split on `;` outside of string literals and line comments.
  var cur = ""
  var inSingle = false; var inDouble = false; var inComment = false
  var i = 0
  while i < content.len:
    let ch = content[i]
    if inComment:
      if ch == '\n': inComment = false
      inc i; continue
    if inSingle:
      cur.add(ch)
      if ch == '\'' and (i == 0 or content[i-1] != '\\'): inSingle = false
    elif inDouble:
      cur.add(ch)
      if ch == '"' and (i == 0 or content[i-1] != '\\'): inDouble = false
    elif ch == '-' and i+1 < content.len and content[i+1] == '-':
      inComment = true; inc i; continue
    elif ch == '\'': inSingle = true; cur.add(ch)
    elif ch == '"':  inDouble = true; cur.add(ch)
    elif ch == ';':
      let s = cur.strip()
      if s != "": result.add(s)
      cur = ""
    else: cur.add(ch)
    inc i
  let s = cur.strip()
  if s != "": result.add(s)

proc importFromSql*(b: Backend, inFile: string) =
  ## Load a SQL file into SQLite. Runs each statement through the MySQL→SQLite
  ## translator so both native SQLite dumps and MySQL dumps are accepted.
  let content = readFile(inFile)
  var ok = 0; var fail = 0
  for raw in splitSql(content):
    let s = raw.strip()
    if s == "" or s.startsWith("--"): continue
    # Run through translator — handles MySQL syntax; falls back to raw SQL for
    # SQLite-native statements (PRAGMA, etc.) which translate() passes through.
    let t = translate(s)
    let finalSql = if t.sql != "": t.sql else: s
    try:
      discard b.run(finalSql)
      inc ok
    except Exception as e:
      warn "Import skip: " & e.msg & "  SQL: " & s[0 ..< min(80, s.len)]
      inc fail
  info "Imported " & $ok & " statements (" & $fail & " skipped)"

# ---------------------------------------------------------------------------
# MySQL migration (only compiled with -d:withMysql)
# ---------------------------------------------------------------------------

when defined(withMysql):
  proc exportToMysql*(b: Backend, connStr: string) =
    let m  = parseMysqlUri(connStr)
    let my = db_mysql.open(m.host & ":" & $m.port, m.user, m.pass, m.dbname)
    defer: my.close()
    for tbl in b.tableList():
      info "Exporting table: " & tbl
      let schema = b.tableSchema(tbl)
      var s = schema
      s = s.replace(re"(?i)\bINTEGER PRIMARY KEY\b", "INT NOT NULL AUTO_INCREMENT PRIMARY KEY")
      s = s.replace(re"(?i)\bREAL\b", "DOUBLE")
      s = s.replace(re"(?i)\bBLOB\b", "LONGBLOB")
      try:
        my.exec(db_mysql.sql("DROP TABLE IF EXISTS `" & tbl & "`"))
        my.exec(db_mysql.sql(s))
      except Exception as e:
        warn "Could not create table " & tbl & ": " & e.msg
        continue
      var cols: DbColumns
      var count = 0
      for row in b.db.instantRows(cols, db_sqlite.sql("SELECT * FROM \"" & tbl & "\"")):
        var vals: seq[string]
        for i in 0..<row.len:
          let v = row[i]
          if v == "": vals.add("NULL")
          else: vals.add("'" & v.replace("'", "''") & "'")
        try:
          my.exec(db_mysql.sql("INSERT INTO `" & tbl & "` VALUES(" & vals.join(",") & ")"))
          inc count
        except Exception as e:
          warn "Row insert failed in " & tbl & ": " & e.msg
      info "  → " & $count & " rows"

  proc importFromMysql*(b: Backend, connStr: string) =
    let m  = parseMysqlUri(connStr)
    let my = db_mysql.open(m.host & ":" & $m.port, m.user, m.pass, m.dbname)
    defer: my.close()
    for row in my.rows(sql"SHOW TABLES"):
      let tbl = row[0]
      info "Importing table: " & tbl
      for cr in my.rows(db_mysql.sql("SHOW CREATE TABLE `" & tbl & "`")):
        var schema = cr[1]
        schema = schema.replace(re"(?i)\s*ENGINE\s*=\s*\w+", "")
        schema = schema.replace(re"(?i)\s*DEFAULT\s+CHARSET\s*=\s*\w+", "")
        schema = schema.replace(re"(?i)\s*COLLATE\s*=\s*\w+", "")
        schema = schema.replace(re"(?i)\s*ROW_FORMAT\s*=\s*\w+", "")
        schema = schema.replace(re"(?i)\bAUTO_INCREMENT\b", "")
        schema = schema.replace(re"(?i)\bUNSIGNED\b", "")
        schema = schema.replace(re"(?i)\bINT\s*\(\d+\)\b", "INTEGER")
        schema = schema.replace(re"(?i)\bVARCHAR\s*\(\d+\)\b", "TEXT")
        schema = schema.replace(re"(?i)\b(TINY|MEDIUM|LONG)?TEXT\b", "TEXT")
        schema = schema.replace(re"(?i)\bDATETIME\b", "TEXT")
        schema = schema.replace(re"(?i)\bTIMESTAMP\b", "TEXT")
        schema = schema.replace(re",\s*\)", "\n)")
        try:
          b.db.exec(db_sqlite.sql("DROP TABLE IF EXISTS \"" & tbl & "\""))
          b.db.exec(db_sqlite.sql(schema))
        except Exception as e:
          warn "Could not create table " & tbl & ": " & e.msg
          break
      var count = 0
      var mycols: DbColumns
      for row2 in my.instantRows(mycols, db_mysql.sql("SELECT * FROM `" & tbl & "`")):
        var vals: seq[string]
        for i in 0..<row2.len:
          let v = row2[i]
          if v == "": vals.add("NULL")
          else: vals.add("'" & v.replace("'", "''") & "'")
        try:
          b.db.exec(db_sqlite.sql("INSERT INTO \"" & tbl & "\" VALUES(" & vals.join(",") & ")"))
          inc count
        except Exception as e:
          warn "Row insert failed in " & tbl & ": " & e.msg
      info "  → " & $count & " rows"

else:
  proc exportToMysql*(b: Backend, connStr: string) =
    quit("Recompile with -d:withMysql to enable MySQL migration.", 1)

  proc importFromMysql*(b: Backend, connStr: string) =
    quit("Recompile with -d:withMysql to enable MySQL migration.", 1)
