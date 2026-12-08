terraform {
  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.84"
    }
  }
}

locals {
  instances = flatten([
    for role, cfg in var.node_groups : [
      for i in range(cfg.count) : {
        key  = "${role}-${i + 1}"
        role = role
        idx  = i
        cfg  = cfg
      }
    ]
  ])
  instance_map = { for inst in local.instances : inst.key => inst }
}

resource "proxmox_virtual_environment_vm" "vm" {
  for_each = local.instance_map

  name        = "${each.value.cfg.prefix}-${each.value.idx + 1}"
  description = "Managed by Terraform (K3s Cluster)"
  node_name   = var.proxmox.target_node
  on_boot     = true
  vm_id       = 200 + index(keys(local.instance_map), each.key) # Generate static ID starting at 200

  clone {
    vm_id = var.clone_template_id
  }

  scsi_hardware = "virtio-scsi-single" # Required to use iothread on disks


  cpu {
    cores = each.value.cfg.cores
    type  = "host"
  }

  memory {
    dedicated = each.value.cfg.memory_mb
    floating  = coalesce(each.value.cfg.memory_min_mb, 0)
  }

  agent {
    enabled = true
  }

  disk {
    datastore_id = var.proxmox.storage
    interface    = "scsi0"
    file_format  = "raw"
    size         = coalesce(each.value.cfg.disk_size_gb, var.disk_size_gb)
    discard      = "on"
    ssd          = true
    iothread     = true
  }

  initialization {
    ip_config {
      ipv4 {
        address = "${var.proxmox.subnet_base}${each.value.cfg.ip_start + each.value.idx}/${var.proxmox.cidr_bits}"
        gateway = var.proxmox.gw_ip
      }
    }

    dns {
      servers = var.proxmox.dns_servers
      domain  = var.proxmox.dns_domain
    }

    user_account {
      keys     = compact(split("\n", trimspace(var.sshkeys)))
      password = var.cipassword
      username = var.ciuser
    }
  }

  network_device {
    bridge = var.proxmox.bridge # "k3snet"
  }

  serial_device {} # Required for cloud-init on bpg
}
