# dbpantry-caddy — Caddy with the layer4 module.
#
# Caddy proxies HTTP out of the box; databases speak raw TCP. caddy-l4 adds
# layer-4 proxying, which is what lets ONE front door own the host ports for
# every engine instead of each engine publishing its own.
#
# Built with xcaddy on the Go toolchain pinned in images/bases.tsv (design.md
# D-51, D-133), not in Caddy's own builder image: that image carries the Go of
# the day it was cut, and the binary inherits its standard-library CVEs (the
# 2026-12-07 audit found 12 in Go 1.26.5). Both stages are digest-pinned; the
# runtime stage is Caddy's official image, whose binary is replaced. See
# docs/reference/image-provenance.md.
#
# caddy-l4 is pre-1.0 and its author says to expect breaking changes, so it is
# pinned to an exact release rather than a branch. It is also why MDB_PUBLISH
# defaults to `none` and `direct` remains available: the proxy is a
# convenience, and nothing in this toolkit depends on it to function.

ARG GO_IMAGE=docker.io/library/golang:1.27.4-bookworm@sha256:4fa7c968ba93f1635670522dbb01a2c78150443e1385746924566079f36570ea
ARG CADDY_BASE=docker.io/library/caddy:2.11.9@sha256:4851e54a46b206517c574821bb5cc67f170d2156041e9fbc4c9193b45e84a75b

FROM ${GO_IMAGE} AS builder

# Pinned: a moving reference in the data path of every database connection is
# exactly what pinning exists to prevent. caddy-l4 v0.1.3 requires Caddy
# v2.11.7 or later; Caddy moves with the runtime image's tag, so the version
# the binary reports is the image's. Caddy 2.11.9 and caddy-l4 v0.1.3 already
# require every module version the audit's findings named as fixed.
ARG CADDY_VERSION=v2.11.9
ARG CADDY_L4_VERSION=v0.1.3
ARG XCADDY_VERSION=v0.4.7

RUN go install "github.com/caddyserver/xcaddy/cmd/xcaddy@${XCADDY_VERSION}" \
 && CGO_ENABLED=0 xcaddy build "${CADDY_VERSION}" \
        --output /usr/bin/caddy \
        --with "github.com/mholt/caddy-l4@${CADDY_L4_VERSION}" \
 && /usr/bin/caddy version

FROM ${CADDY_BASE}

# Supply-chain helpers (design.md D-71): mdb-os-upgrade applies the
# distribution's own updates without moving the engine, and mdb-fetch is the
# one way a file is downloaded -- retried, and verified against
# _shared/supply/checksums.txt or a named key fingerprint.
COPY --chmod=0755 _shared/supply/os-upgrade.sh /usr/local/bin/mdb-os-upgrade
COPY --chmod=0755 _shared/supply/fetch.sh /usr/local/bin/mdb-fetch
COPY _shared/supply/checksums.txt /usr/local/share/mdb-supply/checksums.txt
# Alpine's updates since the base digest (design.md D-71).
RUN mdb-os-upgrade

COPY --from=builder /usr/bin/caddy /usr/bin/caddy

RUN caddy version && caddy list-modules | grep -q '^layer4' \
    && echo "layer4 modules present"

LABEL org.opencontainers.image.title="dbpantry-caddy" \
      org.opencontainers.image.description="Caddy with caddy-l4, so one front door can own every engine's host port" \
      org.opencontainers.image.licenses="Apache-2.0"
