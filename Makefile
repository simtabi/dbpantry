# dbpantry — the single entry point for humans and CI.
#
# Targets marked "phase N" are scaffolded but not implemented yet. They fail
# loudly rather than succeeding silently, so `make verify` stays honestly red
# until the feature behind them exists.

SHELL := bash
.SHELLFLAGS := -euo pipefail -c
.DEFAULT_GOAL := help

# The instance home (design.md D-84): .env, secrets/, certs/, backups/ and the
# generated files live there. It is this checkout unless MDB_HOME names
# another directory, so a checkout behaves as it always has.
# make always runs in a checkout, so the home is DBPANTRY_HOME (the binary's
# own setting, --home's environment twin), else MDB_HOME, else this checkout.
HOME_DIR := $(or $(DBPANTRY_HOME),$(MDB_HOME),.)
ENV_FILE ?= $(if $(filter .,$(HOME_DIR)),.env,$(HOME_DIR)/.env)

# One value from the env file, unquoted the way Compose unquotes it
# (scripts/env-lib.sh): KEY="a b" reads as a b, not "a b".
env_get = $(shell bash -c '. scripts/env-lib.sh && mdb_env_get "$$1" "$$2"' _ $(1) $(ENV_FILE) 2>/dev/null)

# The project name comes from the command line or the environment, then from
# COMPOSE_PROJECT_NAME in the env file, then the default. It must be read from
# the file here: exporting a bare "mdb" default would beat .env (Compose ranks
# the environment above .env), so a second checkout with its own name would
# silently drive the first one's containers and volumes. Check 48 keeps it so.
env_project := $(call env_get,COMPOSE_PROJECT_NAME)
COMPOSE_PROJECT_NAME ?= $(or $(env_project),mdb)
export COMPOSE_PROJECT_NAME
ENV_FILE_PROD ?= .env.prod
# The prefix our images are built and run under: MDB_IMAGE_PREFIX from the
# environment, else the one default in scripts/env-lib.sh (localhost). Set but
# empty counts as unset, as it does for the scripts.
MDB_IMAGE_PREFIX := $(or $(MDB_IMAGE_PREFIX),$(shell bash -c '. scripts/env-lib.sh && mdb_image_prefix' 2>/dev/null))
# Every container call goes through scripts/runtime, which picks Docker, Podman
# or nerdctl (CONTAINER_RUNTIME=auto|docker|podman|nerdctl; design.md D-60).
RUNTIME  := scripts/runtime
COMPOSE  := $(RUNTIME) compose

# `make init-prod ENV_FILE=path` targets a specific file; the verify harness
# uses it to render into a temporary directory rather than the repository.
ENV_FILE_ARG := $(if $(filter-out .env,$(ENV_FILE)),$(ENV_FILE),)

# The dbpantry binary (design.md D-68): every target below runs a command of
# it, and the command runs the script the target used to run (refactor plan
# phase 2, docs/reference/cli.md). The binary is built from src/ when a Go file
# changed, so the first target after a change builds it.
GO ?= go
GOLANGCI_LINT_VERSION ?= v2.15.0
# The host build lives in build/<os>/ (macos, linux, windows, freebsd: the
# org's build layout, one folder per OS and nothing else in build/).
HOST_OS := $(shell uname -s | tr '[:upper:]' '[:lower:]' | sed -e 's/^darwin$$/macos/' -e 's/^mingw.*\|^msys.*\|^cygwin.*/windows/')
DBPANTRY := build/$(HOST_OS)/dbpantry

# VERBOSE=1 prints every line the scripts print (image builds, scans,
# backups), not the quiet step tree (design.md D-122). EMOJI=1 draws icons.
ifneq ($(strip $(VERBOSE)),)
export DBPANTRY_VERBOSE := 1
endif
ifneq ($(strip $(EMOJI)),)
export DBPANTRY_EMOJI := 1
endif
GO_VERSION_STAMP := $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
GO_COMMIT_STAMP := $(shell git rev-parse --short HEAD 2>/dev/null || echo none)

# The files the binary embeds (//go:embed: the dashboard's templates and
# assets) are sources too, or an edited page would ship stale.
DBPANTRY_SOURCES := $(shell find src -type f \( -name '*.go' -o -name go.mod -o -name go.sum -o -path '*/templates/*' -o -path '*/resources/*' -o -path '*/locales/*' -o -path '*/notices/*' \))

define build_dbpantry
	@mkdir -p "$(dir $(DBPANTRY))"
	@CGO_ENABLED=0 $(GO) -C src build -trimpath \
		-ldflags "-s -w -X github.com/simtabi/dbpantry/src/internal/cli.version=$(GO_VERSION_STAMP) -X github.com/simtabi/dbpantry/src/internal/cli.commit=$(GO_COMMIT_STAMP)" \
		-o ../$(DBPANTRY) ./cmd/dbpantry
	@printf 'built %s\n' "$(DBPANTRY)" >&2
endef

# The kit the binary embeds (design.md D-85): what the scripts need to run with
# no checkout. Tracked files only, so nothing generated, secret or local (.env,
# secrets/, the generated compose files) can reach it; the verify harness stays
# out. `make kit` copies them into src/internal/kit/files with a MANIFEST of
# modes and checksums, and the binary is rebuilt whenever one of them changes.
KIT_PATHS := scripts docker-compose.yml compose.*.yml engines images config overrides deploy rls .env.example .trivyignore.yaml LICENSE
KIT_FILES := $(shell git ls-files -- $(KIT_PATHS) 2>/dev/null | grep -v '^scripts/verify/')
KIT_MANIFEST := src/internal/kit/files/MANIFEST

$(KIT_MANIFEST): $(KIT_FILES) src/internal/kit/kitgen/main.go src/internal/kit/kit.go
	@printf '%s\n' $(KIT_FILES) | $(GO) -C src run ./internal/kit/kitgen -repo .. -out internal/kit/files

.PHONY: kit
kit: $(KIT_MANIFEST) ## Copy the kit into src/internal/kit/files for the binary to embed

$(DBPANTRY): $(DBPANTRY_SOURCES) $(KIT_MANIFEST)
	$(build_dbpantry)

# The release targets of src/.goreleaser.yaml, built locally into the org's
# layout: build/<os>/dbpantry_<os>_<arch>[.exe] (macos, not darwin) and one
# build/checksums.txt with build/-relative paths, so
# `cd build && shasum -a 256 -c checksums.txt` verifies as it is.
CROSS_TARGETS := linux/amd64 linux/arm64 darwin/amd64 darwin/arm64 windows/amd64 windows/arm64 freebsd/amd64 freebsd/arm64

.PHONY: cross
cross: $(KIT_MANIFEST) ## Build the binary for every release target into build/<os>/, with build/checksums.txt
	@set -e; for t in $(CROSS_TARGETS); do \
		goos=$${t%/*}; arch=$${t#*/}; os=$$goos; ext=; \
		[ "$$goos" = darwin ] && os=macos; [ "$$goos" = windows ] && ext=.exe; \
		mkdir -p build/$$os; \
		CGO_ENABLED=0 GOOS=$$goos GOARCH=$$arch $(GO) -C src build -trimpath \
			-ldflags "-s -w -X github.com/simtabi/dbpantry/src/internal/cli.version=$(GO_VERSION_STAMP) -X github.com/simtabi/dbpantry/src/internal/cli.commit=$(GO_COMMIT_STAMP)" \
			-o ../build/$$os/dbpantry_$${os}_$$arch$$ext ./cmd/dbpantry; \
		printf 'built build/%s/dbpantry_%s_%s%s\n' "$$os" "$$os" "$$arch" "$$ext"; \
	done; \
	cd build && find . -mindepth 2 -type f -name 'dbpantry_*' | sed 's|^\./||' | sort | xargs shasum -a 256 > checksums.txt; \
	printf 'wrote build/checksums.txt (%s files)\n' "$$(grep -c . checksums.txt)"

# Profile selection, in precedence order: PROFILES= on the command line for a
# single run, then MDB_PROFILES in .env permanently, then the documented
# default (SPEC section 7).
env_profiles := $(call env_get,MDB_PROFILES)
COMPOSE_PROFILES := $(shell scripts/profiles "$(or $(PROFILES),$(env_profiles),pg,ui)")
export COMPOSE_PROFILES

# down, status, and logs must see every service regardless of the selected
# profiles, or a running container from another profile becomes invisible and
# un-stoppable through the Makefile.
all_profiles := --profile '*'

# Emit a consistent "not implemented" failure. $(1) is the owning phase.
define unimplemented
	@printf '\033[33m✗ %s\033[0m is scaffolded but not implemented yet (phase %s).\n' "$@" "$(1)" >&2; \
	printf '  See docs/reference/kit.md section 5 for what that phase delivers.\n' >&2; \
	exit 1
endef

.PHONY: help
help: ## Show this help
	@printf 'dbpantry — make targets\n\n'
	@grep -hE '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) \
		| awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2}'
	@printf '\nProfiles: make up PROFILES=pg,mysql,ui\n'

# -----------------------------------------------------------------------------
# Setup
# -----------------------------------------------------------------------------

.PHONY: runtime
runtime: $(DBPANTRY) ## Show the detected container runtime and Compose (CONTAINER_RUNTIME= to force)
	@$(DBPANTRY) runtime info

.PHONY: init
init: $(DBPANTRY) ## Create .env, generate secrets and certs, run check-env
	@$(DBPANTRY) init

.PHONY: init-prod
init-prod: $(DBPANTRY) ## Render .env.prod with prod-safe values
	@ENV_FILE="$(or $(ENV_FILE_ARG),$(ENV_FILE_PROD))" $(DBPANTRY) init --prod

.PHONY: prod-overlay
prod-overlay: $(DBPANTRY) ## Add the prod overlay to COMPOSE_FILE in ENV_FILE (idempotent; for existing prod installs)
	@$(DBPANTRY) config prod-overlay "$(ENV_FILE)"

.PHONY: check-env
check-env: $(DBPANTRY) ## Validate env: sentinels, required vars, port collisions
	@$(DBPANTRY) config validate

.PHONY: certs
certs: $(DBPANTRY) ## Create the toolkit CA and per-engine server certificates
	@$(DBPANTRY) certs init

.PHONY: build
build: $(DBPANTRY) ## Build every image for this architecture (engines, cli, caddy, pgbouncer, patroni)
	@$(DBPANTRY) images build

.PHONY: certs-renew
certs-renew: $(DBPANTRY) ## Rotate server certs with live reload (no downtime)
	@$(DBPANTRY) certs renew

.PHONY: backup-key
backup-key: $(DBPANTRY) ## Make the age key pair that encrypts backups (MDB_BACKUP_ENCRYPT)
	@$(DBPANTRY) backup key

.PHONY: watch
watch: $(DBPANTRY) ## Check once for down engines, stale backups, expiring certs, low disk; alert on each
	@$(DBPANTRY) watch

.PHONY: install install-print uninstall
install: $(DBPANTRY) ## Start the stack at boot; run watch every 15 min and backup verify daily (systemd/launchd)
	@$(DBPANTRY) install

install-print: $(DBPANTRY) ## Show the units install would write; change nothing
	@$(DBPANTRY) install --print

uninstall: $(DBPANTRY) ## Remove the units install wrote (the stack keeps running)
	@$(DBPANTRY) uninstall

.PHONY: certs-trust
certs-trust: $(DBPANTRY) ## Trust the web CA in this machine's store so browsers accept the UIs
	@$(DBPANTRY) certs trust

.PHONY: certs-untrust
certs-untrust: $(DBPANTRY) ## Remove the web CA from this machine's trust store
	@$(DBPANTRY) certs untrust

.PHONY: rotate-secrets
rotate-secrets: $(DBPANTRY) ## Rotate every database password and secret file, applied live
	@$(DBPANTRY) secrets rotate $(if $(YES),--yes,)

.PHONY: secrets-pull
secrets-pull: $(DBPANTRY) ## Fill secrets/ from the 1Password, Vault or SOPS references in secrets.refs
	@$(DBPANTRY) secrets pull

# -----------------------------------------------------------------------------
# Lifecycle
# -----------------------------------------------------------------------------

.PHONY: render
render: $(DBPANTRY) ## Render every templated file (Caddyfile, pgAdmin servers.json)
	@$(DBPANTRY) config render

.PHONY: start
start: $(DBPANTRY) ## Everything in one command: boot PROFILES, provision PROJECTS=name[:engine],..., serve the dashboard
	@$(DBPANTRY) start $(if $(PROJECTS),--project "$(PROJECTS)",) $(if $(NO_DASHBOARD),--no-dashboard,) $(if $(LISTEN),--listen "$(LISTEN)",)

.PHONY: up
up: $(DBPANTRY) ## Boot the stack (never touches data)
	@# check-env --quiet, render-config, gen-compose, scripts/runtime up (which
	@# waits for health on every Compose implementation), exposure-notice.
	@$(DBPANTRY) up

.PHONY: down
down: $(DBPANTRY) ## Stop the stack (never touches data)
	@# No -v, ever. Removing volumes is `make destroy`, which demands a typed
	@# confirmation naming the volume (SPEC section 15).
	@$(DBPANTRY) down

.PHONY: status
status: $(DBPANTRY) ## Show service status
	@$(DBPANTRY) status

.PHONY: logs
logs: $(DBPANTRY) ## Tail service logs
	@$(DBPANTRY) logs

.PHONY: destroy
destroy: $(DBPANTRY) ## Delete data volumes, KEEPING recovery repos (typed confirmation)
	@$(DBPANTRY) destroy $(if $(VOLUME),--volume "$(VOLUME)",--all)

.PHONY: test-profile
test-profile: $(DBPANTRY) ## Boot the tmpfs speed profile and run its checks
	@# render-config, gen-compose, then scripts/runtime up with
	@# docker-compose.yml, compose.engines.yml and compose.test.yml named
	@# explicitly: any -f replaces COMPOSE_FILE, so the engines file must be one.
	@$(DBPANTRY) up --profile test

# -----------------------------------------------------------------------------
# Clients and provisioning
# -----------------------------------------------------------------------------

.PHONY: psql
psql: $(DBPANTRY) ## PostgreSQL shell (socket-first)
	@# Socket-first: faster than TCP and it removes a network surface entirely
	@# (SPEC section 10.1). The pod's PGHOST wins: CloudNativePG's socket is
	@# /controller/run.
	@$(DBPANTRY) shell pg -- sh -c 'exec psql -h "$${PGHOST:-/var/run/postgresql}" -U "$$1"' sh $(or $(USER_NAME),postgres)

.PHONY: mysql
mysql: $(DBPANTRY) ## MySQL shell (socket-first)
	@$(DBPANTRY) shell mysql -- mysql --protocol=socket -uroot \
		-p"$$(cat $(HOME_DIR)/secrets/mysql_root_password.txt)"

.PHONY: mariadb
mariadb: $(DBPANTRY) ## MariaDB shell (socket-first)
	@$(DBPANTRY) shell mariadb -- mariadb --protocol=socket -uroot \
		-p"$$(cat $(HOME_DIR)/secrets/mariadb_root_password.txt)"

.PHONY: mongo
mongo: $(DBPANTRY) ## MongoDB shell (mongosh, authenticated)
	@$(DBPANTRY) shell mongodb -- mongosh \
		"mongodb://$(or $(USER_NAME),root):$$(cat $(HOME_DIR)/secrets/mongodb_root_password.txt)@127.0.0.1:27017/?authSource=admin"

.PHONY: cassandra
cassandra: $(DBPANTRY) ## Cassandra shell (cqlsh, authenticated)
	@$(DBPANTRY) shell cassandra -- cqlsh -u $(or $(USER_NAME),cassandra) \
		-p "$$(cat $(HOME_DIR)/secrets/cassandra_root_password.txt)"

.PHONY: scan
scan: $(DBPANTRY) ## Scan built images for vulnerabilities (honours .trivyignore.yaml)
	@$(DBPANTRY) images scan $(ENGINE)

.PHONY: shell
shell: $(DBPANTRY) ## Open the cli image (tools with no server required)
	@# On the stack's network, with certs/ read-only and backups/ at /work/backups.
	@$(DBPANTRY) tools --image $(MDB_IMAGE_PREFIX)/dbpantry-cli:dev

.PHONY: new-project
new-project: $(DBPANTRY) ## Provision DB + roles + extensions, print the Laravel .env block (FIXTURE=1: in the fixture; SHOW_SECRETS=1: show the password; CREATOR=1: add the PostgreSQL creator role)
	@$(DBPANTRY) project new --name "$(NAME)" --engine "$(or $(ENGINE),pg)" $(if $(FIXTURE),--fixture,) $(if $(SHOW_SECRETS),--show-secrets,) $(if $(CREATOR),--creator,)

# -----------------------------------------------------------------------------
# Backup and restore
# -----------------------------------------------------------------------------

.PHONY: backup
backup: $(DBPANTRY) ## Dump one database (ENGINE= DB=)
	@$(DBPANTRY) backup run --engine "$(ENGINE)" $(if $(DB),--db "$(DB)",)

.PHONY: backup-all
backup-all: $(DBPANTRY) ## Dump every database on every enabled engine, plus PG globals
	@$(DBPANTRY) backup run --all

.PHONY: restore
restore: $(DBPANTRY) ## Guided, confirmed restore (ENGINE= DB= FILE=)
	@$(DBPANTRY) restore --engine "$(ENGINE)" --db "$(DB)" --file "$(FILE)"

.PHONY: pitr-info
pitr-info: $(DBPANTRY) ## Show the recoverable window (ENGINE=pg|mysql|mariadb)
	@$(DBPANTRY) pitr info --engine "$(or $(ENGINE),pg)"

.PHONY: pitr-backup
pitr-backup: $(DBPANTRY) ## Take a PITR backup (ENGINE= TYPE=full|diff|incr)
	@$(DBPANTRY) pitr backup --engine "$(or $(ENGINE),pg)" $(if $(TYPE),--type "$(TYPE)",)

.PHONY: pitr-restore
pitr-restore: $(DBPANTRY) ## Recover to a point in time (ENGINE= TO=<file>:<pos>, or a time for pg)
	@$(DBPANTRY) pitr restore --engine "$(or $(ENGINE),pg)" --to "$(TO)"

.PHONY: verify-backups
verify-backups: $(DBPANTRY) ## Restore the latest set into throwaway containers, assert row counts
	@$(DBPANTRY) backup verify

.PHONY: import
import: $(DBPANTRY) ## Move data in (ENGINE= DB= FROM= or FROM_HOST=)
	@$(DBPANTRY) data import --engine "$(ENGINE)" --db "$(DB)" \
		$(if $(FROM),--from "$(FROM)",) $(if $(FROM_HOST),--from-host "$(FROM_HOST)",) \
		$(if $(FROM_USER),--from-user "$(FROM_USER)",)

.PHONY: export
export: $(DBPANTRY) ## Move data out (ENGINE= DB= [TO=])
	@$(DBPANTRY) data export --engine "$(ENGINE)" --db "$(DB)" $(if $(TO),--to "$(TO)",)

.PHONY: upgrade
upgrade: $(DBPANTRY) ## Guided major-version migration (ENGINE= FROM= TO=)
	@$(DBPANTRY) upgrade --engine "$(ENGINE)" --from "$(FROM)" --to "$(TO)"

# -----------------------------------------------------------------------------
# Scale and HA (SPEC section 21)
# -----------------------------------------------------------------------------

.PHONY: ha-status
ha-status: $(DBPANTRY) ## Show cluster topology and replication lag
	@$(DBPANTRY) ha status

.PHONY: ha-failover
ha-failover: $(DBPANTRY) ## Controlled switchover (typed confirmation required)
	@$(DBPANTRY) ha failover $(if $(NODE),--node "$(NODE)",)

.PHONY: ha-reinit
ha-reinit: $(DBPANTRY) ## Rebuild one replica from the current leader (NODE=)
	@$(DBPANTRY) ha reinit --node "$(NODE)"

# -----------------------------------------------------------------------------
# Verification — real from phase 1, because everything heals against it
# -----------------------------------------------------------------------------

.PHONY: verify
verify: $(DBPANTRY) ## Full acceptance harness (SPEC section 18 as scripts); CHECKS=21,28 or TAGS=pg,backup to narrow
	@$(DBPANTRY) verify --checks "$(CHECKS)" --tags "$(or $(TAGS),$(VERIFY_TAGS))"

.PHONY: verify-fast
verify-fast: $(DBPANTRY) ## Inner-loop subset of the harness
	@$(DBPANTRY) verify --fast

.PHONY: verify-structure
verify-structure: $(DBPANTRY) ## Harness self-test: every check is well-formed and runnable
	@$(DBPANTRY) verify --structure

.PHONY: lint
lint: $(DBPANTRY) ## shellcheck every script in the repository
	@$(DBPANTRY) dev lint

.PHONY: self-update
self-update: $(DBPANTRY) ## Update the toolkit itself, never project data
	@$(DBPANTRY) self-update

# -----------------------------------------------------------------------------
# The dbpantry binary (design.md D-68). The Go module lives in src/, so every
# target runs go with -C src: a bare `go test ./...` at the root finds no
# packages and passes. The binary is built from source only; nothing here
# releases it (docs/reference/manifest.md).
# -----------------------------------------------------------------------------

.PHONY: dbpantry
dbpantry: $(KIT_MANIFEST) ## Build the dbpantry binary into build/<os>/dbpantry (always; other targets build it when src/ changed)
	$(build_dbpantry)

.PHONY: go-ci
go-ci: go-fmt-check go-vet go-test ## What CI runs for the Go module: format check, vet, tests

.PHONY: go-fmt-check
go-fmt-check: ## Fail if any Go file is not gofmt-clean
	@out="$$(gofmt -l src)"; if [[ -n "$$out" ]]; then printf 'not gofmt-clean:\n%s\n' "$$out" >&2; exit 1; fi

.PHONY: go-vet
go-vet: ## go vet the module
	@$(GO) -C src vet ./...

.PHONY: go-test
go-test: $(KIT_MANIFEST) ## Go tests with the race detector (on the generated kit)
	@DBPANTRY_KIT_REQUIRED=1 $(GO) -C src test -race -count=1 ./...

.PHONY: go-lint
go-lint: ## golangci-lint, built with this Go so it understands the stdlib it reads
	@cd src && $(GO) run github.com/golangci/golangci-lint/v2/cmd/golangci-lint@$(GOLANGCI_LINT_VERSION) run ./...

.PHONY: manifest
manifest: $(DBPANTRY) ## Print the engine manifest as JSON (OUTPUT=tsv|helm, MATRIX=versions|engines)
	@$(DBPANTRY) manifest $(if $(MATRIX),--matrix "$(MATRIX)",-o "$(or $(OUTPUT),json)")

.PHONY: endpoints
endpoints: $(DBPANTRY) ## Where to connect to each engine (OUTPUT=json, PROFILES=, PROJECT=, FIXTURE=1)
	@$(DBPANTRY) endpoints -o "$(or $(OUTPUT),table)" $(if $(PROFILES),--profiles "$(PROFILES)",) $(if $(PROJECT),--project "$(PROJECT)",) $(if $(FIXTURE),--fixture,)

.PHONY: dashboard
dashboard: $(DBPANTRY) ## Serve the web dashboard on 127.0.0.1:8484 (LISTEN= AUTH=none|token|password MDB_HOME=)
	@$(if $(MDB_HOME),MDB_HOME="$(MDB_HOME)") $(DBPANTRY) dashboard $(if $(LISTEN),--listen "$(LISTEN)",) $(if $(AUTH),--auth "$(AUTH)",)

.PHONY: demo-dashboard
demo-dashboard: $(DBPANTRY) ## Detached loopback demo at http://127.0.0.1:8484/ (stop|status via scripts/demo-dashboard)
	@MDB_HOME="$(or $(MDB_HOME),/tmp/mdb-live)" LISTEN="$(or $(LISTEN),127.0.0.1:8484)" AUTH="$(or $(AUTH),none)" \
		MDB_BIN="$(CURDIR)/$(DBPANTRY)" scripts/demo-dashboard start

.PHONY: demo-dashboard-stop
demo-dashboard-stop: ## Stop the detached demo on LISTEN (default 127.0.0.1:8484)
	@LISTEN="$(or $(LISTEN),127.0.0.1:8484)" scripts/demo-dashboard stop

.PHONY: fixture-up
fixture-up: $(DBPANTRY) ## Boot disposable tmpfs engines for a test suite, beside the stack (PROFILES=pg,mysql)
	@$(DBPANTRY) fixture up $(if $(PROFILES),--profiles "$(PROFILES)",)

.PHONY: fixture-down
fixture-down: $(DBPANTRY) ## Stop the fixture engines and drop secrets/fixture/ (they hold no volume)
	@$(DBPANTRY) fixture down
