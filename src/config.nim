import std/[parsecfg, strutils, os]

type
  Config* = object
    host*:           string
    port*:           int
    dbPath*:         string
    user*:           string
    password*:       string
    fakeColumnOrder*: bool  ## Rebuild table on ADD COLUMN FIRST/AFTER to preserve order

proc load*(path: string = "config.ini"): Config =
  result = Config(host: "127.0.0.1", port: 3306,
                  dbPath: "data.sqlite", user: "root", password: "",
                  fakeColumnOrder: false)
  if not fileExists(path): return
  let cfg = loadConfig(path)
  result.host            = cfg.getSectionValue("server",   "host",             result.host)
  result.port            = parseInt(cfg.getSectionValue("server", "port",      $result.port))
  result.dbPath          = cfg.getSectionValue("database", "path",             result.dbPath)
  result.user            = cfg.getSectionValue("auth",     "user",             result.user)
  result.password        = cfg.getSectionValue("auth",     "password",         result.password)
  let fco = cfg.getSectionValue("server", "fake_column_order", "false").toLowerAscii().strip()
  result.fakeColumnOrder = fco in ["true", "1", "yes", "on"]
