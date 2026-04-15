# ZFS Pool Initialization DaemonSet
# Runs on every worker node to create/import ZFS pool on attached Hetzner Volume.
# For autoscaler-created nodes (no pre-attached volume), it creates and attaches
# a volume via the Hetzner API automatically.
locals {
  zfs_init_manifest = {
    name     = "zfs-init"
    contents = templatefile("${path.module}/templates/zfs_init.yaml.tftpl", {
      zfs_pool_name   = var.zfs_pool_name
      zfs_volume_size = var.zfs_volume_size_gb
      cluster_name    = var.cluster_name
    })
  }
}
