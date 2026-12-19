#!/usr/bin/env bash
# Monthly cleanup for the Immich LXC (CT100, 192.168.1.20).
# Removes build/package caches left by Immich installs and updates, and trims
# the journal and apt cache. Safe at runtime: none of these are read by the
# running Immich services; the next update simply rebuilds what it needs.
# Deliberately NOT touched: ML models (/opt/immich/cache), mise, .rustup,
# the compiler cache, photos, Postgres.
set -euo pipefail

JOURNAL_MAX="100M"
CACHE_DIRS=(
  /root/.local/share/pnpm
  /root/.cache/pnpm
  /root/.cache/node-gyp
  /root/go/pkg/mod
)

used_kb() { df --output=used -k / | tail -n1 | tr -d ' '; }
log() { logger -t immich-cleanup "$*"; echo "$(date -Is) $*"; }

before=$(used_kb)

for dir in "${CACHE_DIRS[@]}"; do
  if [[ -d "$dir" ]]; then
    # Go module cache files are read-only; make them removable first.
    chmod -R u+w "$dir" 2>/dev/null || true
    rm -rf --one-file-system -- "$dir"
    log "removed $dir"
  fi
done

journalctl --vacuum-size="$JOURNAL_MAX" >/dev/null 2>&1 || log "journal vacuum failed"
apt-get clean

after=$(used_kb)
log "done: freed $(( (before - after) / 1024 )) MiB, root used $(( after / 1024 )) MiB"
