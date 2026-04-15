#!/bin/bash
set -euo pipefail

# ─── Helpers ──────────────────────────────────────────
# Run ZFS commands on the host via nsenter
zfs_cmd()   { nsenter -t 1 -m -- zfs "$@"; }
zpool_cmd() { nsenter -t 1 -m -- zpool "$@"; }

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

# ─── Configure S3 ────────────────────────────────────
mc alias set hetzner "$S3_ENDPOINT" "$S3_ACCESS_KEY" "$S3_SECRET_KEY" --api S3v4 >/dev/null

# ─── Discover backup targets ─────────────────────────
# Only PVCs annotated with zfs-backup/enabled: "true"
get_backup_targets() {
  kubectl get pvc --all-namespaces -o json 2>/dev/null | jq -c '
    .items[]
    | select(
        .metadata.annotations["zfs-backup/enabled"] == "true"
        and .status.phase == "Bound"
      )
    | {
        ns:        .metadata.namespace,
        pvc:       .metadata.name,
        pv:        .spec.volumeName,
        retention: (.metadata.annotations["zfs-backup/retention"] // "'"$BACKUP_RETENTION"'"),
        compress:  (.metadata.annotations["zfs-backup/compression"] // "'"$BACKUP_COMPRESSION"'")
      }
  ' 2>/dev/null || true
}

# ─── Compress helper ──────────────────────────────────
compress_stream() {
  local alg="$1"
  case "$alg" in
    zstd) zstd -T0 -3 ;;
    gzip|*) gzip ;;
  esac
}

compress_ext() {
  local alg="$1"
  case "$alg" in
    zstd) echo "zfs.zst" ;;
    gzip|*) echo "zfs.gz" ;;
  esac
}

# ─── Backup a single dataset ─────────────────────────
backup_dataset() {
  local dataset="$1"
  local pvc_label="$2"
  local retention="$3"
  local compression="$4"

  local ds_safe
  ds_safe=$(echo "$dataset" | tr '/' '_')
  local today
  today=$(date +%Y%m%d-%H%M%S)
  local s3_prefix="hetzner/${S3_BUCKET}/${NODE_NAME}/${ds_safe}"
  local ext
  ext=$(compress_ext "$compression")

  # Verify dataset exists on THIS node
  if ! zfs_cmd list "$dataset" >/dev/null 2>&1; then
    return 0
  fi

  # Create snapshot
  local new_snap="${dataset}@backup-${today}"
  zfs_cmd snapshot "$new_snap"
  log "Created snapshot: $new_snap"

  # Find previous backup snapshot for incremental send
  local prev_snap
  prev_snap=$(zfs_cmd list -H -t snapshot -o name -s creation "$dataset" 2>/dev/null \
    | grep "@backup-" \
    | grep -v "$today" \
    | tail -1) || true

  if [ -n "$prev_snap" ]; then
    # Incremental send — only changed blocks
    log "Incremental backup [$pvc_label]: $prev_snap → $new_snap"
    nsenter -t 1 -m -- zfs send -i "$prev_snap" "$new_snap" \
      | compress_stream "$compression" \
      | mc pipe "${s3_prefix}/incr-${today}.${ext}" >/dev/null
  else
    # Full send
    log "Full backup [$pvc_label]: $new_snap"
    nsenter -t 1 -m -- zfs send "$new_snap" \
      | compress_stream "$compression" \
      | mc pipe "${s3_prefix}/full-${today}.${ext}" >/dev/null
  fi

  log "Upload complete for $pvc_label"

  # Prune old backup snapshots beyond retention
  local to_delete
  to_delete=$(zfs_cmd list -H -t snapshot -o name -s creation "$dataset" 2>/dev/null \
    | grep "@backup-" \
    | head -n -"${retention}") || true

  if [ -n "$to_delete" ]; then
    echo "$to_delete" | while read -r snap; do
      log "Pruning old snapshot: $snap"
      zfs_cmd destroy "$snap" 2>/dev/null || true
    done
  fi
}

# ─── Run one backup cycle ────────────────────────────
run_backup() {
  log "=== Backup cycle starting ==="

  # Check if ZFS pool exists on this node
  if ! zpool_cmd status "$ZFS_POOL" >/dev/null 2>&1; then
    log "Pool '$ZFS_POOL' not found on this node, skipping"
    return 0
  fi

  local count=0
  get_backup_targets | while IFS= read -r target; do
    local pv ns pvc retention compression dataset pvc_label
    pv=$(echo "$target" | jq -r '.pv')
    ns=$(echo "$target" | jq -r '.ns')
    pvc=$(echo "$target" | jq -r '.pvc')
    retention=$(echo "$target" | jq -r '.retention')
    compression=$(echo "$target" | jq -r '.compress')
    dataset="${ZFS_POOL}/${pv}"
    pvc_label="${ns}/${pvc}"

    backup_dataset "$dataset" "$pvc_label" "$retention" "$compression" || \
      log "ERROR: Backup failed for $pvc_label"

    count=$((count + 1))
  done

  log "=== Backup cycle complete ($count targets processed) ==="
}

# ─── Calculate seconds until next cron occurrence ─────
# Simplified: parse HH:MM from cron "M H * * *" format
seconds_until_next() {
  local schedule="$1"
  local cron_min cron_hour
  cron_min=$(echo "$schedule" | awk '{print $1}')
  cron_hour=$(echo "$schedule" | awk '{print $2}')

  # If cron fields are wildcards, run every hour
  if [ "$cron_hour" = "*" ]; then
    echo 3600
    return
  fi

  local now target diff
  now=$(date +%s)
  target=$(date -d "$(date +%Y-%m-%d) ${cron_hour}:${cron_min}:00" +%s 2>/dev/null) || {
    # Fallback if date -d not available
    echo 86400
    return
  }

  diff=$((target - now))
  if [ "$diff" -le 0 ]; then
    diff=$((diff + 86400))
  fi
  echo "$diff"
}

# ─── Main loop ────────────────────────────────────────
log "ZFS Backup Agent starting"
log "  Pool:        $ZFS_POOL"
log "  Schedule:    $BACKUP_SCHEDULE"
log "  Retention:   $BACKUP_RETENTION snapshots"
log "  Compression: $BACKUP_COMPRESSION"
log "  S3 Endpoint: $S3_ENDPOINT"
log "  S3 Bucket:   $S3_BUCKET"
log "  Node:        $NODE_NAME"

# Initial delay — let the cluster stabilize after boot
sleep 60

while true; do
  sleep_seconds=$(seconds_until_next "$BACKUP_SCHEDULE")
  log "Next backup in ${sleep_seconds}s (~$((sleep_seconds / 3600))h)"
  sleep "$sleep_seconds"

  run_backup || log "ERROR: Backup cycle failed"
done
