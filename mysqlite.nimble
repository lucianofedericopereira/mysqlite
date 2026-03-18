# Package
version       = "0.1.0"
author        = "Luciano Federico Pereira"
description   = "MySQL wire protocol server backed by SQLite — drop-in local dev proxy"
license       = "LGPL-2.1"
srcDir        = "src"
bin           = @["mysqlite"]

# Dependencies
requires "nim >= 2.0.0"
requires "db_connector >= 0.1.0"
requires "zippy >= 0.10.0"
requires "checksums >= 0.1.0"
requires "timezones >= 0.5.0"

# Tasks
task test, "Run unit tests":
  exec "nim c -r tests/test_translator.nim"

task compat, "Run end-to-end compatibility tests (starts mysqlite internally)":
  exec "bash tests/test_compat.sh"
