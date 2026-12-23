#!/usr/bin/env bash
# verify: Compose gives each web UI at least as long to start as the Helm chart does, so a busy host does not fail make up (no container)
# tags: fast ui
# phase: 2

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# pgAdmin builds its database on a first boot. The chart allowed it 300s and
# Compose 180s, so `make up` failed on a loaded host while the server was still
# starting (check 15, 2026-12-23). A longer start period delays no healthy start.
probe="$(awk '/startupProbe:/ { f = 1 } /readinessProbe:/ { f = 0 } f && /(periodSeconds|failureThreshold):/ { print $2 }' \
    deploy/helm/dbpantry/templates/ui.yaml | tr '\n' ' ')"
read -r period threshold extra <<<"$probe"
[[ "$period" =~ ^[0-9]+$ && "$threshold" =~ ^[0-9]+$ && -z "$extra" ]] || vfail "could not read the chart's one UI startupProbe: $probe"
allowed=$(( period * threshold ))
for svc in phpmyadmin adminer pgadmin; do
    got="$(awk -v s="  $svc:" '$0 == s { f = 1; next } f && /^  [a-z]/ { exit } f && /start_period:/ { sub(/s$/, "", $2); print $2 }' docker-compose.yml)"
    [[ "$got" =~ ^[0-9]+$ ]] || vfail "$svc has no start_period in seconds (got '$got')"
    (( got >= allowed )) || vfail "$svc may take ${got}s to start under Compose, but ${allowed}s on Kubernetes"
done
vinfo "phpMyAdmin, Adminer and pgAdmin have at least the chart's ${allowed}s to start"
