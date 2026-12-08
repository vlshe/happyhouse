terraform {
  required_version = ">= 1.3.0, < 2.0.0"

  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.84"
    }
    local = {
      source  = "hashicorp/local"
      version = "~> 2.5"
    }
  }

  backend "local" {
    path = "terraform.tfstate"
  }
}

locals {
  common = yamldecode(file("${path.module}/../../../global_vars.yml"))
}

module "k3s_nodes" {
  source = "../../modules/proxmox_vm"

  node_groups = var.node_groups
  proxmox = merge(var.proxmox, {
    target_node = var.proxmox.target_node != "" ? var.proxmox.target_node : var.proxmox_sdn_node
    bridge      = local.common.network.vnet_id
    gw_ip       = local.common.network.gateway_ip
    subnet_base = "${join(".", slice(split(".", local.common.network.gateway_ip), 0, 3))}."
    dns_servers = local.common.network.dns_servers
    dns_domain  = local.common.network.dns_domain
  })

  clone_template_id = var.clone_template_id
  disk_size_gb      = var.disk_size_gb
  ciuser            = var.ciuser
  cipassword        = var.vm_password
  sshkeys           = var.ssh_public_key
}
