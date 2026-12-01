# dbpantry-cli — every client tool, no server.
#
# SPEC decision 12: CLI tools are not daemons, so the one-process-per-container
# rule does not apply to them. This is the one place a combined image is right,
# and it exists so the tools are usable with NO engine container running --
# inspecting a dump, restoring into a remote host, or opening a shell against
# a database that lives somewhere else entirely.
#
# Build context is images/, like every other image here.
ARG BASE_IMAGE=docker.io/library/debian:12-slim@sha256:abd67ffcfa541b485a3dff59865ab629aa048a6c613e639d36e7456b0b229241
# The Go toolchain the gotools stage builds with; pinned in images/bases.tsv
# (row `toolchain go`) and passed by scripts/build, like BASE_IMAGE.
ARG GO_IMAGE=docker.io/library/golang:1.27.4-bookworm@sha256:4fa7c968ba93f1635670522dbb01a2c78150443e1385746924566079f36570ea

# =============================================================================
# Go tools, rebuilt from their upstream release tags on a patched toolchain
# (design.md D-51). The released binaries carry the Go standard library of the
# day they were cut, and their CVEs with it; the same tag rebuilt on current Go
# does not. Cross-compiled on the build platform: arm64 is never emulated.
# =============================================================================
FROM --platform=$BUILDPLATFORM ${GO_IMAGE} AS gotools

ARG TARGETOS
ARG TARGETARCH
COPY --chmod=0755 _shared/gotools/build.sh /usr/local/bin/build-go-tool
COPY _shared/gotools/floors.txt /usr/local/share/build-go-tool/floors.txt

# rclone: its vulnerable dependencies (grpc, x/net) are raised from
# _shared/gotools/floors.txt (design.md D-70). VersionSuffix is cleared so the
# binary reports v1.75.1 rather than a -DEV build.
ARG RCLONE_VERSION=1.75.1
RUN LDFLAGS="-X github.com/rclone/rclone/fs.VersionSuffix=" \
    build-go-tool rclone https://github.com/rclone/rclone "v${RCLONE_VERSION}" . /out/rclone

# age and age-keygen (design.md D-113): the host's fallback for encrypting and
# decrypting backups and for making their key pair, when it has no age itself.
ARG AGE_VERSION=1.3.2
RUN build-go-tool age https://github.com/FiloSottile/age "v${AGE_VERSION}" ./cmd/age /out/age \
 && build-go-tool age-keygen https://github.com/FiloSottile/age "v${AGE_VERSION}" ./cmd/age-keygen /out/age-keygen

# Percona's MongoDB exporter (design.md D-115), run by the mongodb-exporter
# service from this image, so it can read its password from a secret file
# rather than from the container's environment.
ARG MONGODB_EXPORTER_VERSION=0.54.0
RUN build-go-tool mongodb_exporter https://github.com/percona/mongodb_exporter "v${MONGODB_EXPORTER_VERSION}" . /out/mongodb_exporter

FROM ${BASE_IMAGE}

ARG PG_CLIENT_VERSION=17

LABEL org.opencontainers.image.title="dbpantry-cli" \
      org.opencontainers.image.description="PostgreSQL, MySQL and MariaDB clients, dump/restore tools, and the dbpantry scripts" \
      org.opencontainers.image.vendor="Simtabi LLC" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.source="https://github.com/simtabi/dbpantry"

ENV DEBIAN_FRONTEND=noninteractive

# Supply-chain helpers (design.md D-71): mdb-os-upgrade applies the
# distribution's own updates without moving the engine, and mdb-fetch is the
# one way a file is downloaded -- retried, and verified against
# _shared/supply/checksums.txt or a named key fingerprint.
COPY --chmod=0755 _shared/supply/os-upgrade.sh /usr/local/bin/mdb-os-upgrade
COPY --chmod=0755 _shared/supply/fetch.sh /usr/local/bin/mdb-fetch
COPY _shared/supply/checksums.txt /usr/local/share/mdb-supply/checksums.txt
RUN mdb-os-upgrade

RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        gnupg \
        jq \
        less \
        openssl \
        procps \
        unzip \
        zstd; \
    rm -rf /var/lib/apt/lists/*

# PostgreSQL client from PGDG so its major matches the engines this toolkit
# runs, rather than whatever Debian happens to ship.
RUN set -eux; \
    . /etc/os-release; \
    install -d /usr/share/postgresql-common/pgdg; \
    # Retried, and accepted only if it is the PGDG signing key
    # (pgdg-B97B0AFC..., ACCC4CF8) -- the fetch that once failed a verify run on
    # a reset stream, and that nothing checked when it succeeded.
    mdb-fetch --fingerprint B97B0AFCAA1A47F044F244A07FCC7D46ACCC4CF8 \
        https://www.postgresql.org/media/keys/ACCC4CF8.asc \
        /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc; \
    echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] https://apt.postgresql.org/pub/repos/apt ${VERSION_CODENAME}-pgdg main" \
        > /etc/apt/sources.list.d/pgdg.list; \
    apt-get update; \
    apt-get install -y --no-install-recommends "postgresql-client-${PG_CLIENT_VERSION}"; \
    rm -rf /var/lib/apt/lists/*

# MySQL-family clients. Debian's mariadb-client also provides the `mysql` and
# `mysqldump` names, so both families work from one package.
#
# Worth knowing: those names are MariaDB's implementations. For INTERACTIVE use
# against MySQL that is fine, but scheduled dumps deliberately do not run from
# here -- each backup sidecar runs on its own engine's image so it uses that
# engine's native dump tool (see docker-compose.yml).
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends mariadb-client; \
    rm -rf /var/lib/apt/lists/*

# rclone for S3-compatible targets, matching the engine images' version.
# rclone from the gotools stage (design.md D-51).
COPY --from=gotools /out/rclone /out/age /out/age-keygen /out/mongodb_exporter /usr/local/bin/
RUN set -eux; rclone version | head -1

# The toolkit scripts, so backup/restore/new-project are available here too.
COPY --chmod=0755 cli/entrypoint.sh /usr/local/bin/mdb-entrypoint

# No server runs here, so there is no engine user to drop to and nothing
# listening. Running as a non-root user keeps a mounted host directory from
# being written as root.
RUN set -eux; \
    useradd --create-home --uid 1000 --shell /bin/bash mdb
USER mdb
WORKDIR /work

ENTRYPOINT ["/usr/local/bin/mdb-entrypoint"]
CMD ["bash"]
