# dbpantry-mariadb — MariaDB with baked configuration, supervised by s6.
#
# Build context is images/, not images/mariadb/, so this shares the init
# scripts and s6 tree with the MySQL image (see images/_shared/mysql-family).
#
# BASE_IMAGE is passed digest-pinned from images/bases.tsv.
ARG BASE_IMAGE=docker.io/library/mariadb:11.8.9@sha256:6422478cb8e159f080fb1d8ccf65101e26fe51385787fde7d16c3b165a331f15
# The Go toolchain the gotools stage builds with; pinned in images/bases.tsv
# (row `toolchain go`) and passed by scripts/build, like BASE_IMAGE.
ARG GO_IMAGE=docker.io/library/golang:1.27.5-bookworm@sha256:d545147393d9f53226bb60624f0f53a6173493c9d3eb456ec800e15b9152036e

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

# gosu: the tag the base image already ships, and the binary its entrypoint and
# ours call. Every finding against it was in the Go standard library.
ARG GOSU_VERSION=1.19
RUN build-go-tool gosu https://github.com/tianon/gosu "$GOSU_VERSION" . /out/gosu

# rclone: its vulnerable dependencies (grpc, x/net) are raised from
# _shared/gotools/floors.txt (design.md D-70). VersionSuffix is cleared so the
# binary reports v1.75.1 rather than a -DEV build.
ARG RCLONE_VERSION=1.75.1
RUN LDFLAGS="-X github.com/rclone/rclone/fs.VersionSuffix=" \
    build-go-tool rclone https://github.com/rclone/rclone "v${RCLONE_VERSION}" . /out/rclone

# age (design.md D-113): encrypts each dump to MDB_BACKUP_AGE_RECIPIENT. Only
# the encrypting binary: the private key never reaches this image.
ARG AGE_VERSION=1.3.2
RUN build-go-tool age https://github.com/FiloSottile/age "v${AGE_VERSION}" ./cmd/age /out/age

FROM ${BASE_IMAGE}

ARG ENGINE_VERSION=11.8
ARG S6_OVERLAY_VERSION=3.2.3.2

LABEL org.opencontainers.image.title="dbpantry-mariadb" \
      org.opencontainers.image.description="MariaDB with dbpantry configuration and tooling, supervised by s6-overlay" \
      org.opencontainers.image.vendor="Simtabi LLC" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.source="https://github.com/simtabi/dbpantry"

# Numeric, not "root": Incus cannot resolve a name for a volume's owner (check 113).
USER 0
ENV DEBIAN_FRONTEND=noninteractive

# Supply-chain helpers (design.md D-71): mdb-os-upgrade applies the
# distribution's own updates without moving the engine, and mdb-fetch is the
# one way a file is downloaded -- retried, and verified against
# _shared/supply/checksums.txt or a named key fingerprint.
COPY --chmod=0755 _shared/supply/os-upgrade.sh /usr/local/bin/mdb-os-upgrade
COPY --chmod=0755 _shared/supply/fetch.sh /usr/local/bin/mdb-fetch
COPY _shared/supply/checksums.txt /usr/local/share/mdb-supply/checksums.txt
# Ubuntu's updates only; MariaDB's own repository is left out, so the server the
# digest pins does not move (design.md D-71). This replaced the libssl3 and apt
# --only-upgrade lines.
RUN OS_UPGRADE_PROBE='mariadbd --version' mdb-os-upgrade

# Ubuntu 24.04, so apt. The base already carries tar, xz, zstd, gosu, procps
# and openssl; curl and unzip are what it lacks (design.md D-17).
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates curl unzip; \
    rm -rf /var/lib/apt/lists/*

# rclone from upstream rather than the distribution, so both engine images
# carry the same version (SPEC section 6.1).
# gosu, rclone from the gotools stage (design.md D-51). gosu replaces
# the base image's copy in place, so its entrypoint keeps calling the same path.
COPY --from=gotools /out/gosu /out/rclone /out/age /usr/local/bin/
RUN set -eux; gosu --version; gosu nobody true; rclone version | head -1

RUN set -eux; \
    case "$(uname -m)" in \
        x86_64)  s6_arch='x86_64' ;; \
        aarch64) s6_arch='aarch64' ;; \
    esac; \
    url="https://github.com/just-containers/s6-overlay/releases/download/v${S6_OVERLAY_VERSION}"; \
    mdb-fetch "${url}/s6-overlay-noarch.tar.xz" /tmp/s6-noarch.tar.xz; \
    mdb-fetch "${url}/s6-overlay-${s6_arch}.tar.xz" /tmp/s6-arch.tar.xz; \
    tar -C / -Jxpf /tmp/s6-noarch.tar.xz; \
    tar -C / -Jxpf /tmp/s6-arch.tar.xz; \
    rm -f /tmp/s6-noarch.tar.xz /tmp/s6-arch.tar.xz

COPY _shared/mysql-family/s6/ /etc/s6-overlay/s6-rc.d/
COPY _shared/mysql-family/user-bundles.d/ /etc/s6-overlay/user-bundles.d/
COPY _shared/mysql-family/scripts/ /usr/local/lib/mdb/

ENV MDB_ENGINE=mariadb

RUN set -eux; \
    chmod +x /usr/local/lib/mdb/*.sh; \
    chmod +x /etc/s6-overlay/s6-rc.d/mdb-engine/run; \
    chmod +x /etc/s6-overlay/s6-rc.d/mdb-slowlog/run; \
    mkdir -p /etc/mysql/conf.d /var/run/mysqld; \
    chown -R mysql:mysql /var/run/mysqld

ENV S6_CMD_WAIT_FOR_SERVICES_MAXTIME=0 \
    S6_BEHAVIOUR_IF_STAGE2_FAILS=2 \
    S6_KEEP_ENV=1

HEALTHCHECK --interval=10s --timeout=30s --start-period=300s --retries=5 \
    CMD test ! -f /run/mdb/converge-failed && /usr/local/lib/mdb/healthy.sh || exit 1
# healthy.sh: the real server, never the entrypoint's temporary one. The start
# period is convergence's own readiness deadline and the chart's startupSeconds,
# so a slow first boot is not called unhealthy while it still works (check 149).
# The marker test makes a timed-out convergence an UNHEALTHY container
# rather than a healthy-looking engine missing its pooler account --
# convergence itself cannot exit non-zero, because that halts client-mode
# containers (docker run <image> psql/mysql) where no server ever starts.

EXPOSE 3306

ENTRYPOINT ["/init"]
