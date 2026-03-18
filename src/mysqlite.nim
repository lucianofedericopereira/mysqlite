## mysqlite — MySQL wire protocol proxy backed by SQLite.
import std/[asyncnet, asyncdispatch, os, logging, strformat, strutils, terminal, times]
import ./config
import ./backend
import ./connection
import ./migrate
import ./procs as procs
import ./stats as stats

# ---------------------------------------------------------------------------
# Logo
# ---------------------------------------------------------------------------

const Logo = """
  ┏┳┓╻ ╻┏━┓┏━┓╻  ╻╺┳╸┏━╸
  ┃┃┃┗┳┛┗━┓┃┓┃┃  ┃ ┃ ┣╸
  ╹ ╹ ╹ ┗━┛┗┻┛┗━╸╹ ╹ ┗━╸"""

proc printHelp() =
  echo """
mysqlite — MySQL wire protocol proxy backed by SQLite

USAGE:
  mysqlite [options]
  mysqlite export --to <dest>    [--config <file>] [--db <sqlite>]
  mysqlite import --from <src>   [--config <file>] [--db <sqlite>]

SERVER OPTIONS:
  --config <file>    Config file (default: config.ini)
  --db <path>        SQLite database path (overrides config)
  --port <n>         Port to listen on (default: 3306)
  --host <ip>        Bind address (default: 127.0.0.1)
  --verbose          Enable debug logging (disables TUI)

MIGRATE:
  export --to mysql://user:pass@host/dbname   Copy SQLite → MySQL
  export --to dump.sql                        Dump SQLite to SQL file
  import --from mysql://user:pass@host/dbname Copy MySQL → SQLite
  import --from dump.sql                      Load SQL file into SQLite

EXAMPLES:
  mysqlite                              Start server with config.ini
  mysqlite --port 3307 --db dev.sqlite  Custom port and database
  mysqlite export --to dump.sql
  mysqlite import --from mysql://root:@localhost/wordpress
"""

# ---------------------------------------------------------------------------
# TUI state
# ---------------------------------------------------------------------------

var tuiActive {.global.} = false

proc fmtNum(n: int): string =
  ## Format integer with thousands separator.
  let s = $n
  var r = ""
  for i, ch in s:
    if i > 0 and (s.len - i) mod 3 == 0: r.add(',')
    r.add(ch)
  r

proc renderStats(host: string, port: int) =
  ## Overwrite the stats line in-place.
  let t     = now().format("HH:mm:ss")
  let line  = fmt"  {t}  ║  conns: {stats.activeConns} active / {fmtNum(stats.totalConns)} total" &
              fmt"  ║  queries: {fmtNum(stats.totalQueries)}  ║  [{host}:{port}]   [q / Ctrl+C] quit"
  let padded = line & spaces(max(0, terminalWidth() - line.len))
  stdout.write("\r" & padded)
  stdout.flushFile()

proc tuiRefresh(host: string, port: int) {.async.} =
  while tuiActive:
    renderStats(host, port)
    await sleepAsync(500)

# ---------------------------------------------------------------------------
# Keyboard thread — press q or Esc to quit
# ---------------------------------------------------------------------------

proc keyboardThread(arg: pointer) {.thread.} =
  while true:
    try:
      let ch = getch()
      if ch in {char(3), char(27), 'q', 'Q'}:   # Ctrl+C, Esc, q, Q
        stdout.write("\r\n")
        stdout.flushFile()
        quit(0)
    except: break

# ---------------------------------------------------------------------------
# Server
# ---------------------------------------------------------------------------

proc serve(cfg: Config, verbose: bool) {.async.} =
  let b = backend.open(cfg.dbPath)
  procs.ensureProcTable(b)

  let server = newAsyncSocket()
  server.setSockOpt(OptReuseAddr, true)
  try:
    server.bindAddr(Port(cfg.port), cfg.host)
  except OSError as e:
    if tuiActive:
      stdout.write("\r\n")
    stderr.writeLine fmt"✗  Cannot bind {cfg.host}:{cfg.port} — {e.msg}"
    stderr.writeLine fmt"   Kill any process on that port:  fuser -k {cfg.port}/tcp"
    quit(1)

  server.listen()

  if not verbose:
    # TUI banner
    echo Logo
    echo ""
    echo fmt"  database   {cfg.dbPath}"
    echo fmt"  listening  {cfg.host}:{cfg.port}"
    echo ""
    tuiActive = true
    var kbThread: Thread[pointer]
    createThread(kbThread, keyboardThread, nil)
    asyncCheck tuiRefresh(cfg.host, cfg.port)
  else:
    info fmt"mysqlite listening on {cfg.host}:{cfg.port}  db={cfg.dbPath}"

  while true:
    let client = await server.accept()
    # Wrap in an anonymous async proc so an unhandled Defect in one connection
    # cannot propagate to asyncCheck and crash the entire server.
    let safeHandle = proc(): Future[void] {.async.} =
      try:
        await handleConnection(client, b, cfg)
      except:
        discard  # handleConnection already logs; swallow to protect serve()
    asyncCheck safeHandle()

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

proc main() =
  var logger = newConsoleLogger(fmtStr = "$time [$levelname] ", useStderr = true)
  addHandler(logger)
  logger.levelThreshold = lvlWarn   # quiet by default

  let args = commandLineParams()

  if "--help" in args or "-h" in args:
    printHelp(); quit(0)

  var cfgFile  = "config.ini"
  var verbose  = false
  var dbOver   = ""
  var portOver = 0
  var hostOver = ""
  var mode     = "serve"
  var endpoint = ""

  var i = 0
  while i < args.len:
    case args[i]
    of "--config": inc i; cfgFile = args[i]
    of "--db":     inc i; dbOver  = args[i]
    of "--port":   inc i; portOver = parseInt(args[i])
    of "--host":   inc i; hostOver = args[i]
    of "--verbose": verbose = true
    of "export":
      mode = "export"
      if i+1 < args.len and args[i+1] == "--to": inc i; inc i; endpoint = args[i]
    of "import":
      mode = "import"
      if i+1 < args.len and args[i+1] == "--from": inc i; inc i; endpoint = args[i]
    of "--to":   inc i; endpoint = args[i]
    of "--from": inc i; endpoint = args[i]
    else: discard
    inc i

  if verbose:
    logger.levelThreshold = lvlDebug

  var cfg = config.load(cfgFile)
  if dbOver   != "": cfg.dbPath = dbOver
  if portOver != 0:  cfg.port   = portOver
  if hostOver != "": cfg.host   = hostOver

  case mode
  of "export":
    if endpoint == "": echo "Error: --to required"; quit(1)
    let b = backend.open(cfg.dbPath)
    if endpoint.startsWith("mysql://"): exportToMysql(b, endpoint)
    else: dumpToSql(b, endpoint)
  of "import":
    if endpoint == "": echo "Error: --from required"; quit(1)
    let b = backend.open(cfg.dbPath)
    if endpoint.startsWith("mysql://"): importFromMysql(b, endpoint)
    else: importFromSql(b, endpoint)
  else:
    waitFor serve(cfg, verbose)

main()
