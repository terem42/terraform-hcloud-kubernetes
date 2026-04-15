# ZFS Backup to S3
# Streams ZFS snapshots to Hetzner S3-compatible Object Storage.
# Only backs up PVCs annotated with zfs-backup/enabled: "true".
locals {
  zfs_backup_manifest = var.zfs_backup_enabled ? {
    name     = "zfs-backup"
    contents = templatefile("${path.module}/templates/zfs_backup.yaml.tftpl", {
      zfs_pool_name      = var.zfs_pool_name
      backup_schedule    = var.zfs_backup_schedule
      backup_retention   = var.zfs_backup_retention_count
      backup_compression = var.zfs_backup_compression
      s3_endpoint        = var.zfs_backup_s3_endpoint
      s3_bucket          = var.zfs_backup_s3_bucket
      s3_access_key      = var.zfs_backup_s3_access_key
      s3_secret_key      = var.zfs_backup_s3_secret_key
      backup_image       = var.zfs_backup_image
    })
  } : null
}
