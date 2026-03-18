BIN     := mysqlite
NIMBLE  := nimble
CFG     := config.ini

.PHONY: all build run test compat wordpress clean help

all: build

## Build the binary
build:
	$(NIMBLE) build -y

## Run with local config.ini
run: build
	./$(BIN) --config $(CFG) --verbose

## Unit tests (translator logic, no server needed)
test:
	$(NIMBLE) test

## End-to-end SQL compatibility tests (starts/stops mysqlite internally)
compat: build
	bash tests/test_compat.sh

## Dump database to SQL file: make dump OUT=dump.sql
dump: build
	./$(BIN) export --to $(OUT) --config $(CFG)

## Load SQL file into database: make load IN=dump.sql
load: build
	./$(BIN) import --from $(IN) --config $(CFG)

## WordPress integration test (downloads WP, installs, serves on :8080)
wordpress: build
	cd tests/wordpress && ./run.sh

wordpress-stop:
	cd tests/wordpress && ./run.sh stop

wordpress-clean:
	cd tests/wordpress && ./run.sh clean

## Remove build artifacts and local databases
clean:
	rm -f $(BIN)
	rm -rf nimcache/
	rm -f *.sqlite *.sqlite-shm *.sqlite-wal

help:
	@grep -E '^##' Makefile | sed 's/## //'
	@echo ""
	@echo "Targets: build run test compat wordpress wordpress-stop wordpress-clean clean"
