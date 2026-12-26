# Acceptance

Every acceptance criterion in [SPEC](spec.md) section 18, mapped to the check
that proves it — and the ones nothing proves yet, named rather than omitted.

The harness is the definition of done: SPEC section 18 *is* `scripts/verify/`,
so a green `make verify` is the criteria being met rather than a proxy for it.

## Section 18

| # | Criterion | Proven by | State |
|---|---|---|---|
| 1 | Clone → `make init` → `make up` gives PG + Adminer in two commands; profiles bring the rest; Caddy serves every UI over HTTPS | `15-compose-lifecycle`, `18-ui-front-door` | Covered |
| 2 | `make init-prod` renders a prod env passing `check-env`, TLS enforced, nothing published but Caddy, ports remappable from `.env` | `26-prod-profile-guards`, `06-check-env-enforces`, `147-init-prod-builds-caddy` (a host with no image built and no `age`) | Covered |
| 3 | Each engine image runs standalone with only a password env; EMBED toggles self-backup and metrics | `08-pg-standalone-run`, `16-mysql-family-boot`, `24-metrics-and-embed` | Covered |
| 4 | Version switch 17→18 uses a new volume, leaves the old intact; `make upgrade` migrates, and refuses while a container uses the volume (D-160); same for MySQL 8.4→9.7 (SPEC wrote 16→17 and 8.0→8.4; moved to the maintained pairs by D-57) | `14-version-switch`, `29-upgrade-migrates-data` | Covered |
| 5 | MySQL and MariaDB run concurrently, phpMyAdmin sees both | `16-mysql-family-boot`, `18-ui-front-door` | Covered |
| 6a | Two projects per engine, isolated roles, cross-access denied | `13-triplet-isolation`, `28-new-project`, `34-new-project-every-engine` | Covered |
| 6b | PG RLS demo passes | `36-rls-demo` | Covered |
| 7a | Fresh VPS path ends TLS-only, unpublished or firewalled, no UI exposed | `20-tls-enforced-prod`, `26-prod-profile-guards` | Covered |
| 7b | Nightly S3 backups | `39-offsite-backup`, `check-env` prod guard | Covered — dumps via rclone, WAL via pgBackRest's S3 repo |
| 7c | PITR active for PG | `37-pitr-recovers` | Covered |
| 7c+ | PITR for MySQL and MariaDB (beyond spec) | `40-mysql-family-pitr` | Covered |
| 8 | Restore drill with row-count verification; `backup-all` produces per-database dumps plus PG globals; `verify-backups` restores the latest set green | `21-backup-restore-roundtrip`, `22-backup-all-and-verify` | Covered |
| 9 | `make psql` over the shared unix socket; a sidecar mounting the socket volume connects with no TCP | `19-unix-sockets` | Covered |
| 10 | `sslmode=verify-full` against the toolkit CA succeeds; prod MySQL-family plaintext refused | `12-pg-tls`, `20-tls-enforced-prod` | Covered |
| 11a | CI matrix green | `.github/workflows/ci.yml` | Not verifiable from a local checkout — see below |
| 11b | trivy clean or waived with notes | `38-trivy-waivers`, CI scan step | Covered |
| 11c | Repo and image-history grep finds no credential | `03-secret-scan-repo`, `23-image-history-secrets` | Covered |

## Sections 21 and 22

| Criterion | Proven by |
|---|---|
| Killing the Patroni leader elects a new one; the write port follows and the read port serves replicas only, on a stack of its own whatever host ports are taken | `27-ha-failover` |
| etcd runs a quorum of at least three | `27-ha-failover`, `check-env` |
| No engine, of any paradigm, accepts unauthenticated connections | `32-every-engine-auth` |
| No trust or empty-password auth anywhere, including loopback | `30-no-trust-auth` |
| Every engine descriptor is complete, consistent, and honestly declared | `31-engine-descriptors` |
| The pooler multiplexes and holds no application password (PostgreSQL) | `33-pooler-works` |
| The pooler refuses plaintext and requires TLS upstream under enforcement, still accepts plaintext in dev, and holds mutual TLS end to end under MDB_MTLS (PostgreSQL) | `68-pooler-tls` |
| The pooler lets a project's user in and holds verifiers, not passwords (MySQL and MariaDB, D-161) | `35-proxysql-verifiers` |
| Every engine family can provision a project | `34-new-project-every-engine` |
| PITR recovers to a point in time (PostgreSQL) | `37-pitr-recovers` |
| PITR recovers to a point in time (MySQL and MariaDB) | `40-mysql-family-pitr` |
| Vulnerability waivers are package-scoped, justified, and expire | `38-trivy-waivers` |
| No Dockerfile passes a dnf-only flag to microdnf | `43-microdnf-flags` |
| Go dependency floors are one file every image reads, never inline, compared by semver | `69-go-floors` |
| Images take distribution updates whole, download only through a verified, retried helper; CI gates findings where caused | `70-supply-chain` |
| Every profile combination renders with one authenticating pooler per upstream; prod publishes only poolers and the front door; the backup sidecars mount `MDB_BACKUP_DIR` as `scripts/backup` resolves it; `design.md` section 2 names every rendered service and its image | `71-compose-profiles-render` |
| Every service drops privileges, has a health signal, is limited under prod and takes secrets as files; exceptions must stay needed | `72-service-hardening` |
| Our images are named `localhost/` by default, nothing names a remote registry for them, and a set `MDB_IMAGE_PREFIX` or `global.imageRegistry` reaches every one | `73-images-local-by-default` |
| Every make target runs the `dbpantry` command `docs/reference/parity.tsv` names; every row names a real command and an existing proof; every documented target has a row (phase 2) | `74-parity-ledger` |
| No leftover old product name outside its history | `44-no-old-name` |
| Cassandra's replaced JARs are pinned by checksum and installed | `45-cassandra-jars` |
| Every relative link in the Markdown docs resolves | `46-doc-links-resolve` |
| Every compose mount source, build context and dockerfile exists or is generated | `47-compose-paths-exist` |
| Runtime detection (Docker, Podman, nerdctl, overrides) is correct, a new adapter plugs in without core changes, make honours the env file's project name, and no script calls a container CLI directly | `48-runtime-detection` |
| The binary finds the container runtime when PATH is only `/usr/bin:/bin` (Docker Desktop and peers live under well-known dirs) | `79-runtime-path-extras` |
| A convergence stage clears a stale converge-failed marker before it can write one, so a restart after a failed convergence comes back healthy | `80-converge-marker-cleared` |
| Every image reference is fully qualified, so Podman and nerdctl resolve the same image as Docker | `49-images-fully-qualified` |
| Env values with spaces or special characters are double-quoted, and every reader unquotes them | `50-env-values-quoted` |
| Markdown files use lowercase slug names, except git and GitHub conventional files (README.md, CHANGELOG.md, ...) | `51-markdown-names` |
| Scripts reach services only through the backend layer, every backend implements the verb contract, and the Compose backend runs the same commands as before | `52-backend-layer` |
| Apple container through socktainer is detected, refused without compose.apple.yml, and builds load into its image store | `53-apple-container` |
| The Kubernetes backend renders .env to Helm values, keeps the verb contract pinned to MDB_K8S_CONTEXT, and the chart renders every engine hardened | `54-kubernetes-backend` |
| Kubernetes HA renders Patroni (Kubernetes DCS, pg/pg-ro on role labels, pg_hba and pg_ident under postgresql:) or a CloudNativePG Cluster only with its operator, and backup CronJobs wait for the database and prune only their own claim | `55-kubernetes-ha` |
| A restore that fails exits non-zero and says FAILED instead of "complete", and good pg and mysql dumps still restore; run in an isolated scratch checkout | `56-restore-failures` |
| rotate-secrets changes MySQL and MariaDB root (every host row), project owner and read-only passwords, the new ones log in over TCP and the old ones are refused; run in a scratch checkout, with the operator's secrets/ hashed before and after | `57-rotate-secrets` |
| The Incus backend (run by hand on a live host, D-137; not in CI) keeps the verb contract, maps every verb onto incus-compose and incus pinned to the project, and reads ic-healthd health; against stub binaries | `58-incus-backend` |
| `scripts/backup` and `verify-backups` honour `MDB_BACKUP_DIR` from `.env`; `restore` refuses a dump with no checksum unless `MDB_RESTORE_ALLOW_UNVERIFIED=yes`; `upgrade` exits non-zero when its restore fails; against a stub runtime in a throwaway root | `59-data-scripts-refuse` |
| Checks track every volume they create, count only their own project's volumes, and wait past a budget only while work is visibly in progress; no check removes a volume or uses a project without a test prefix (`mdbverify`, `mdbscratch`, `mdb-verify-`), names an operator volume, or reaches the checkout's `backups/`, every check gets a private `MDB_BACKUP_DIR`, and no check stops the operator's stack: a `make down` runs only in the check's own stack (`scratch_stack` or `use_test_project`) | `60-verify-hygiene` |
| `rotate-secrets` republishes `secrets/` to the backend after the superuser changes, so a CloudNativePG operator takes the new password; on a kind cluster (`MDB_VERIFY_KIND_CONTEXT`), `make up` returns with the Cluster ready and the Secret, file and database agree after rotation | `61-cnpg-rotate-secrets` |
| With `MDB_HOME` apart from the kit, the Kubernetes backend deploys from the home on a local cluster (`MDB_VERIFY_K8S_CONTEXT`): the published Secret and a login match the home's password, a project and its dump land in the home, and the kit is unchanged | `91-kubernetes-separate-home` |
| The web CA's root goes into each platform's trust store (macOS keychain, Linux system store and every browser's own: Chrome's two places, each Firefox profile, and those of snaps and flatpaks, Windows user store under WSL), is found again by fingerprint, and no key is ever handed to a store; a cancelled macOS password dialog fails and leaves nothing behind; a browser on Linux without `certutil` is a failure that names the package, and one store that refuses fails the run without stopping the others; every UI's certificate chains to that CA, `http://` redirects to the published HTTPS port, phpMyAdmin reads its configuration and pgAdmin's API answers a browser | `92-web-ca-trust`, `18-ui-front-door` |
| `certs list` names every dbpantry web CA a machine trusts and `certs prune` removes all but this home's, only dbpantry's own, only on a typed `PRUNE`; a removal the OS did not make is a failure; the same holds in real Debian and Oracle Linux stores | `158-web-ca-prune`, `157-web-ca-real-stores` |
| With `MDB_BACKUP_ENCRYPT=true` every dump, from the host or the backup sidecar, is age ciphertext with no plaintext beside it and a checksum of the ciphertext; it restores only with the private key, which no container can read; `verify-backups` restores it; check-env refuses encryption without a valid public key | `93-backup-encryption`, `06-check-env-enforces` |
| A failed backup (also on the schedule), low disk, a stale backup, an expiring certificate and a stopped engine each raise an alert to `MDB_ALERT_WEBHOOK_URL`, as JSON with a bearer token that never appears on a command line; `dbpantry watch` is quiet and exits 0 on a healthy stack, 1 when it raised one | `94-alerts` |
| MariaDB, MongoDB and Cassandra export metrics; the monitoring profile's Prometheus scrapes only the engines in `MDB_PROFILES`, all up, loads the dbpantry alert rules and publishes no port; no exporter shows a password in `docker inspect` | `95-metrics` |
| A server certificate near expiry is renewed by `dbpantry watch` and by `certs --heal` (`up`) from the same CA, served with no engine restart; with `MDB_CERT_AUTO_RENEW=false` it is only alerted; no script, engine hook or pooler puts a MySQL-family password on a command line, on the host or in the container | `96-cert-renewal`, `87-probes-bounded-and-quiet` |
| `dbpantry install` writes systemd units (system or `--user`) or launchd agents that start the stack at boot and schedule `watch` and `backup verify`, by absolute path and with no secret; installing again changes nothing; `uninstall` removes exactly those and does not stop the stack | `97-host-install` |
| `secrets.refs` fills `secrets/` from `op`, `vault` or `sops` with no value on a command line; a differing store value is reported and never written over the file; `up --heal` tolerates drift and an outage; `init` takes a listed secret from the store | `98-secret-sources` |
| `secrets rotate` applies a listed secret's new store value to PostgreSQL, then the file; leaves it alone while the store is unchanged; changes nothing when the store is unreadable | `99-rotate-from-store` |
| The harness finds checks numbered 100 and up, runs them in numeric order, and selects one by number | `100-three-digit-checks` |
| The chart runs Adminer, phpMyAdmin and pgAdmin for the ui profile, on the Compose pins, as ClusterIP Services covered by the NetworkPolicy, ready only when they answer, with pgAdmin in server mode and able to bind its port | `101-kubernetes-uis` |
| With the backup profile the chart schedules a restore check per engine (throwaway server as a native sidecar with `/dev/shm` sized as the engine's, claim read-only, bundle unpacked as its own files, no password in the manifest), and `backup verify` on Kubernetes runs them and fails when one fails | `102-kubernetes-verify-backups` |
| On a local cluster the three UIs answer through `kubectl port-forward`, a backup Job writes a pg dump, and `backup verify` runs the restore-check Job, which restores it and proves its rows | `109-kubernetes-uis-and-restore-live` |
| The backup bundle holds every script `scripts/backup` and `scripts/verify-backups` source or run, and both start from the unpacked bundle | `110-kubernetes-backup-bundle` |
| The chart runs the poolers, exporters and Prometheus for the pooler, metrics and monitoring profiles from the descriptors and on the Compose pins, `ClusterIP` only, and an Ingress only for the UIs and Prometheus that run, behind a policy for those pods | `111-kubernetes-poolers-metrics` |
| On a local cluster an application role connects through `pg-pooler`, a new MySQL user through `mysql-pooler` after `pooler sync`, and Prometheus reports every exporter up | `112-kubernetes-poolers-metrics-live` |
| Every image a named volume is mounted into sets `USER` as a number, which Incus can resolve for a volume's owner | `113-image-user-numeric` |
| A backup of an engine that is not running fails, says so and leaves no dump | `114-backup-engine-down` |
| `new-project --creator` gives a PostgreSQL project `<name>_user_creator` (LOGIN CREATEDB CREATEROLE, not a superuser) that creates databases and roles and cannot reach superuser; refused off PostgreSQL; reported by `endpoints` only when provisioned; dropped with the project | `107-pg-creator-role` |
| The restore check's command, run as its pod runs it, restores a real pg dump and proves its rows, and fails a dump that lost them | `103-verify-backups-local-server` |
| `verify-backups` reports a restore that failed (a truncated dump) as a failed restore with its error, never as an empty database | `105-verify-backups-restore-errors` |
| `make upgrade` moves MariaDB 11.8 data to 12.3 with the root password read inside the containers, and leaves the 11.8 volume intact | `106-upgrade-mysql-family` |
| `make upgrade` moves MySQL 8.4 data and an application account, with its password and grant, to 9.7, with the root password read inside the containers, and leaves the 8.4 volume intact | `108-upgrade-mysql` |
| The `dbpantry` manifest says exactly what `engine-lib.sh` loads, key by key for every engine, agrees on implemented, buildable and pooler, generates the same CI matrix as `scripts/ci-matrix`, and shares check 31's eight-paradigm vocabulary | `62-manifest-matches-engine-lib` |
| No engine list is written out in the files phase 1 derives from the descriptors (helm-values, the Kubernetes backend, ci-matrix, profiles, gen-compose, the workflows), and no Go source names an engine; each exemption names its reason and must still match | `63-no-engine-literals` |
| `dbpantry fixture up` boots healthy engines on tmpfs and `fixture down` leaves no volume, in a scratch checkout | `64-fixture-leaves-no-volume` |
| The Helm chart has a block for every implemented engine and restates image, tag, port, paths and the root password file exactly as the descriptors do | `65-helm-values-match-manifest` |
| With the files `fixture up` uses, no implemented engine or pooler mounts a volume (from `compose config`, no daemon) | `66-fixture-overlay-no-volume` |
| `build/` holds only `targets.txt`, `nfpm.yaml`, `checksums.txt`, `archives/` and one flat folder per OS (`macos`, never `darwin`; no `dist/`); a self-test proves each defect is refused | `67-build-layout` |
| The off-site push is wired, authenticated, and fails loudly | `39-offsite-backup` |
| Configuration reproduces, data persists, recovery data outlives `destroy` | `41-state-survives` |
| Every image is official, upstream, or justified | `42-image-provenance` |
| The RLS kit isolates tenants, including from the table owner | `36-rls-demo` |
| Repository layout matches spec.md section 15 | `01-repo-structure` |
| No floating tags anywhere; every upstream image is digest-pinned | `02-pinned-versions` |
| Every shell script is shellcheck-clean | `04-shellcheck-clean` |
| Every MDB_ variable in use is documented in .env.example | `05-env-documented` |
| Every image that has a Dockerfile builds, and all four eventually exist | `07-images-build` |
| Every extension named in spec section 5 actually creates | `09-pg-extensions` |
| S6 init stages run in order and PostgreSQL shuts down cleanly | `10-s6-init-and-shutdown` |
| Engines run non-root, cap-dropped, and read-only where tolerated | `11-container-hardening` |
| Our images honour the official images' env and initdb.d semantics | `17-official-env-compat` |
| The test profile runs on tmpfs with durability deliberately off | `25-test-profile` |
| MDB_PUBLISH and MDB_PORT_BASE set in the environment but not in the env file are refused by gen-compose, not ignored | `75-publish-reads-env-file` |
| New-project's PostgreSQL extension loop runs each CREATE EXTENSION with the default IFS, so the compose command still splits into words | `76-pg-extension-loop-ifs` |
| With MDB_HOME apart from the kit, the stack boots, provisions and backs up, and nothing is written into the kit | `77-separate-home` |
| The dbpantry binary alone, in an empty directory, extracts its kit with checksums, runs init into ~/.config/dbpantry, plans up, and restores a tampered kit | `78-bare-binary` |
| A secret file named in .env resolves against the instance home on the host and /run/secrets in a container | `81-secret-paths` |
| A project's volumes are its own, never another project's whose name starts the same way | `82-project-volumes` |
| A subnet moved off an overlapping pool is written only to the env file of the project being started | `83-network-subnet-owner` |
| Every service that runs one of our own images can build it, so `up` builds whatever is missing | `84-images-build-on-demand` |
| Up re-issues a server certificate whose SANs no longer cover the stack, from the same CA, and leaves current ones alone | `85-certs-heal` |
| Scripts/build builds every `images/<name>/Dockerfile` by name, and a full build builds them all | `86-images-buildable-by-name` |
| Scripts/scan scans every image scripts/build builds, under the same tag, and an unknown name fails | `88-images-scannable-by-name` |
| Every file the binary keeps in the instance home is gitignored, so a checkout used as the home cannot commit one | `89-instance-files-ignored` |
| The detached demo dashboard runs on its own home's stack, never the caller's project or profiles | `90-demo-dashboard-own-home` |
| Build-go-tool retries every step that reaches the network (clone, module fetches) three times before it fails the image build | `104-go-tool-retry` |
| No MySQL-family file setting points into /dev, so the official entrypoint never chowns /dev (no container) | `115-mysql-family-no-dev-paths` |
| An engine that runs its upstream image reads its root password from a file it can open as its own user (0644, mounted as a Compose secret), and an older 0600 file is healed on up (scratch home, nothing booted) | `116-upstream-image-secret` |
| The self-hosted workflow is opt-in through RUNS_ON (simtabi/ci-vm's switch), never runs a fork's pull request, and keeps a read-only token and a timeout on every job (no container) | `117-self-hosted-workflow` |
| No check pipes a container's logs, a file it prints with cat, or a page it fetched with curl, into an early-exiting grep, which under pipefail reads a found line as missing (no container) | `118-no-early-exit-log-grep` |
| `MDB_BACKEND=<backend> make init` writes the backend into the new .env, and a plain init leaves the template's default (no container) | `119-init-keeps-backend` |
| Scripts/pitr itself recovers a MySQL and a MariaDB database to a binary-log coordinate on a scratch stack, with the root password never on a command line (scratch stack) | `120-pitr-script-mysql` |
| Every image under images/ is built and Trivy-scanned by CI and by a release, not only the engines | `121-every-image-scanned` |
| No script writes a temporary file at a predictable name such as /tmp/name.$$; temporary files come from mktemp, private to the operator | `122-no-predictable-temp-files` |
| The off-site push skips, and names, dumps the pushing user cannot read, instead of failing the whole push; check-env warns when plaintext dumps meet an S3 push | `123-backup-push-skips-unreadable` |
| Every workflow a pull request starts cancels its superseded runs (a concurrency group with cancel-in-progress), and the release workflow never cancels one | `124-workflow-concurrency` |
| No check passes because no container runtime is reachable; a missing runtime fails (need_runtime), it is never a skip or a pass | `125-no-pass-without-runtime` |
| Rotate-secrets writes each new password beside the file it replaces, inside secrets/, and removes it however the script ends | `126-rotate-secrets-temp-files` |
| Every service in docker-compose.yml has a healthcheck, and Caddy's probes a loopback-only listener in both Caddyfiles | `127-ui-healthchecks` |
| PgAdmin runs with the hardening anchor on an unprivileged port that Caddy and its healthcheck use, and in server mode (its own login) under prod | `128-pgadmin-hardening` |
| The HA images install exact, verified versions: Patroni's Python packages from a hash-locked requirements file, pgBouncer at a pinned package version, and the chart's CloudNativePG image by digest | `129-ha-supply-pins` |
| The HA etcd quorum is wired for TLS with client and peer certificate auth, switched by MDB_HA_ETCD_SCHEME alone, with Patroni and the certificates following it | `130-etcd-tls-wiring` |
| With MDB_HA_ETCD_SCHEME=https the HA stack elects a leader over TLS, and etcd refuses plain http and any client without a certificate from the toolkit CA | `131-etcd-tls-live` |
| On a real cluster Cassandra serves its metrics through the cassandra-metrics Service, and Prometheus scrapes it and reports the cassandra job up (needs a local cluster) | `132-kubernetes-cassandra-metrics` |
| Cassandra is healthy only once its superuser credential is settled over CQL, in the image and in the chart | `133-cassandra-ready-marker` |
| PostgreSQL is healthy only once its convergence (pooler objects, PITR stanza and first full backup) has finished, in the image and in the chart, with a start period that covers it and no convergence step that can outlast it | `134-pg-converged-marker` |
| PostgreSQL's first PITR backup waits long enough for WAL under load, retries, and logs why it failed | `135-pg-first-backup-resilient` |
| Live checks and new-project tell a running-but-unhealthy engine from a broken provisioning hook | `136-live-checks-need-healthy` |
| Up refuses to take over a Compose project another existing home runs, recognises this home's own containers under the engine's translated paths, and takes over, saying so, a project whose home has been deleted | `137-up-refuses-another-home` |
| PostgreSQL's convergence waits for the real server (the supervised postmaster, ready), never the entrypoint's init server, whatever listen_addresses says, and always finishes and writes its marker, within its deadline, when pgBackRest hangs, fails without an ERROR line or fails with one (the real script, stubbed commands, no container) | `138-pg-converge-finishes` |
| Scripts/build and the Compose backend's up stop before work when the container engine is not answering, naming every installed engine and its state, and a build that runs out of disk says where the engine's disk is and how to grow or reclaim it (stubbed adapters, no container) | `139-build-explains-engine` |
| MySQL and MariaDB convergence waits for the real server, never the entrypoint's temporary init server, which answers on the same socket with networking off (the script's own readiness loop, stubbed client, no container) | `140-mysql-converge-waits-real-server` |
| The harness runs checks in VERIFY_JOBS lanes at once (at most 8), slowest last run first, runs a check marked "# alone:" first with nothing beside it, reports the rest in numeric order, still stops one that outruns its timeout, stops and fails a run that reaches VERIFY_BUDGET, and on an interrupt stops every check and waits for its cleanup (a planted harness, no container) | `141-parallel-lanes` |
| No product script or library pipes into an early-exiting grep, and no check pipes a whole array or file into one, which under pipefail can read a found line as missing (no container) | `142-no-early-exit-grep-in-scripts` |
| A lane that ends without writing its check's verdict (killed, out of memory, a full temp dir) is failed and named, and the run still ends (a planted harness, no container) | `143-lane-lost-verdict` |
| No check installs its own EXIT trap, which would replace the harness's and skip its container and file cleanup (no container) | `144-checks-keep-the-harness-trap` |
| A lane's search for free ports stops at the end of the lane's own block rather than walking into the next lane's (no container) | `145-lane-port-walk-bounded` |
| A check stopped by its timeout runs no further line, whether or not it traps TERM (no container) | `146-timeout-stops-check-first` |
| Rotate-secrets says why a MySQL-family password change failed, in the client's own words, without printing any part of the new password (no container) | `148-rotate-shows-mysql-error` |
| MySQL and MariaDB are healthy only once the real server runs, never on the entrypoint's temporary init server, in the image and in the chart, with a start period that covers a slow first boot | `149-mysql-health-real-server` |
| Every path an image declares as a VOLUME is mounted by the service that runs it, for PostgreSQL 17 and 18, so no start creates an anonymous volume that make down leaves behind | `150-image-volumes-mounted` |
| A stack on PostgreSQL 18 keeps its data in the named pg18 volume, so it survives make down and make up | `151-pg18-data-survives-down` |
| A closed terminal (HUP) or a TERM stops the checks the harness is running, in lanes, alone or one at a time, and lets each clean up (a planted harness, no container) | `152-hangup-stops-every-check` |
| A laned run whose output goes to a file names a failed check at once and reports progress while an earlier check holds the results back, and its summary gives the host's load (a planted harness, no container) | `153-harness-shows-progress` |
| Every healthcheck, in the Compose files and the images, gives its probe at least 30 seconds, so a busy host does not report a working service unhealthy (no container) | `154-health-probe-timeouts` |
| Stopping the Kubernetes backend's port-forward stops kubectl itself, and no check leaves one running (a stub kubectl, no cluster) | `155-port-forward-stops` |
| A harness run first removes what the checks of a killed run left (their projects, containers, volumes, networks and scratch trees), and never a running check's or anything without a test name | `156-dead-run-swept` |
| A laned run starts no second check that uses the container engine while it answers slowly, goes on once it answers, never stops altogether, and names containers the engine lost track of (a planted harness and a stub engine) | `159-slow-engine-holds-lanes` |
| Every script that reads a file's mode tries GNU stat before BSD's, whose -f means the file system on Linux | `160-stat-gnu-first` |
| Stopping a finished command's watchdog is immediate however early it comes, and a check's cleanup runs in the check itself, never in a process it started (no container) | `161-watchdog-stop-race` |
| Every engine, pooler and backup service stops when asked, and none has to be killed at the end of the grace period | `162-services-stop-cleanly` |

## What is not proven

Stated plainly, because a criterion quietly dropped from a report is worse than
one that is openly outstanding.

**CI matrix green (11a).** The workflow is written — the matrix derived from
the engine descriptors, images built per version per architecture, each scanned
by trivy — and the repository now has a GitHub remote, but this local copy
cannot see whether a run there has gone green. What is verified locally: the YAML parses, `scripts/ci-matrix`
produces the seven (engine, version) pairs, the exact build path succeeds for
a non-default version, and the trivy invocation was run by hand against a built
image; no waiver is left in `.trivyignore.yaml`. Calling that
"green" would still be a claim about something that has not run.

This is the one criterion that cannot be closed from a local checkout: it is
proven by a green run on GitHub, not by anything in this repository.

## Beyond the specification

Work the spec did not ask for, done because the gaps were real once the rest
existed. Recorded here so the harness's size is explained rather than assumed.

| What | Why | Check |
|---|---|---|
| PITR for MySQL and MariaDB | The spec asks only for PostgreSQL. Leaving two engines recoverable only to the last dump, in a toolkit that advertises verified restores, would be a strange asymmetry. | `40` |
| Vulnerability waivers must justify themselves | "trivy clean **or waived with notes**" — the notes half is what decays, and an ignore file is trivially abused to make a scanner green. An expiry date makes the revisit mechanical rather than a promise (D-58). | `38` |
| Replacing Cassandra's vulnerable JARs | Waiving them made every build depend on a date, for libraries whose fixes Cassandra had not shipped. Replacing them is tested rather than assumed safe (D-55). | `45` |
| Image provenance | "Use official images" erodes one convenient third-party rebuild at a time, each defensible alone. | `42` |
| State lifetimes | Configuration, data and recovery data have three different lifetimes and get confused with each other; each confusion has a distinct failure. | `41` |
| Pooler credential handling | A pooler that holds every application password is a second place every credential lives. | `33`, `35` |

## A note on running the harness

Every check has been observed green, individually or in a clean run. The last
full run was on 2026-12-26, on Ubuntu 26.04 (arm64) with Docker Engine 29, the
Kubernetes checks on a kind cluster included (design.md D-151 to D-156). On
OrbStack on 2026-12-24, 156 checks took 72m51s in 4 lanes on a machine other
projects were using, so that run was given a larger budget
(`VERIFY_BUDGET=5400`). On a quieter machine, 142 checks took 29m27s on
2026-12-09, which leaves the default 1800s budget little margin.

Docker can reclaim unused images partway through a long run when the disk is
short: one run logged eight images present at build time and one at the end.

The harness says so itself. It lists the images at the start, and a check whose
image has since vanished rebuilds it; if that fails, it reports an environment
failure rather than the misleading "run: make build". The summary counts the
images that went missing (check 156).

If a full run matters to you, free disk space first ([Disk space](../runbooks/operations.md#disk-space)). CI's runners do not share
this limit.

### Bounds and progress

No step of a run can wait for ever, and none waits silently (design.md D-127):

- **Each check's lines appear as it prints them**, then its verdict and how long it took (`✓ pass  29s`).
- **A check is stopped after `VERIFY_CHECK_TIMEOUT` seconds** (1800). It gets 120 seconds to clean up, and is then failed as `stopped after Ns`; the run goes on to the next check.
- **Waits are deadlines in seconds.** `wait_for 180` and `wait_ready 180` end 180 seconds after they start. Each probe they run is stopped after at most `MDB_PROBE_TIMEOUT` seconds (30), so a probe that hangs cannot hold a wait past its deadline. They used to count tries, so a slow probe stretched "180" to many minutes, and one that never returned waited for ever.
- **A stack that never turns healthy fails `compose up --wait`** after `MDB_WAIT_TIMEOUT` seconds (600 in the harness). `make up` itself sets no limit unless you set one.
- **The dbpantry binary is built once per run** and shared, where each check that needed it used to build its own.
- **Checks run in lanes, and a run has a budget** (design.md D-139). `VERIFY_JOBS` checks run at once (4 by default; `VERIFY_JOBS=1 make verify` runs them one by one). Their output is printed in numeric order as each finishes. A check that shares anything with another (the operator's stack, the checkout's files, the images, a fixed port) carries `# alone: <why>` under its `# phase:` line and runs first, with no other check beside it; check 141 fails a check that changes shared state without one. `VERIFY_JOBS` is 1 to 8, because a lane takes its ports and subnets from one of eight blocks. A whole run that reaches `VERIFY_BUDGET` seconds (1800) fails, even when every check passed: no check runs past what is left of the budget, and one that would start with none left is failed as not run. Ctrl-C, a TERM or closing the terminal stops every running check, in a lane or alone, waits for its cleanup, then exits 130 (check 152). If the run itself is killed, the next one starts by removing what its checks left (check 156). A check that fails while an earlier one still holds the output back is named at once, and a run writing to a file prints a progress line every `VERIFY_PROGRESS` seconds (60); the summary gives the host's load average at the start and end beside its CPU count (check 153). While other checks run, no more start as long as the container engine takes over `VERIFY_ENGINE_SLOW` seconds (5; 0 never waits) to list its containers, except checks that only read files; the summary says so, and names containers the engine lists without a name, which only restarting it clears (design.md D-148, check 159). If `docker ps` takes seconds with no check running, look for an app that watches Docker: with Podman Desktop open it took 16 to 42s, and 0 to 1s once it was closed (2026-12-25). A lane that ends without writing its check's verdict (killed, out of memory, a full disk) fails that check as "no verdict" once its process group has been stopped (TERM, then KILL after `VERIFY_LOST_GRACE` seconds, 130), so the run still ends (design.md D-143, check 143). Lanes start the checks that took longest last run first (`run/verify-durations.tsv`, or `VERIFY_DURATIONS`; design.md D-141), so a slow check numbered late does not finish alone at the end.

### Kubernetes checks

Five checks need a live Kubernetes cluster and skip without one: 61, 91, 109,
112 and 132. Point them at a local cluster's kubectl context:

```bash
MDB_VERIFY_K8S_CONTEXT=kind-dbpantry-verify MDB_VERIFY_KIND_CONTEXT=kind-dbpantry-verify make verify CHECKS=61,91,109,112,132
```

| Variable | Turns on | Accepts |
|---|---|---|
| `MDB_VERIFY_K8S_CONTEXT` | 91, 109, 112 and 132 | a local context: `kind-<name>`, `orbstack` (OrbStack's built-in cluster), `docker-desktop`, `rancher-desktop` or `minikube` |
| `MDB_VERIFY_KIND_CONTEXT` | the live half of 61 (its stub half always runs) | a kind context, `kind-<name>`, with the CloudNativePG operator installed ([Kubernetes](../guides/kubernetes.md#cloudnativepg)) |

- **Each check deploys into its own throwaway `mdbscratch*` namespace** and deletes it afterwards, so the cluster's other workloads are left alone.
- **Set both variables on a full `make verify`** to run these checks with the rest, in the same lanes and under the same `VERIFY_BUDGET`.
- **Create a kind cluster** with `kind create cluster --name dbpantry-verify`; its context is then `kind-dbpantry-verify`. The [Kubernetes guide](../guides/kubernetes.md) lists the tools the backend needs.

---

[← Docs index](../../README.md#documentation)
