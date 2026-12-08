terraform {
  required_version = ">= 1.3.0, < 2.0.0"

  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.84"
    }
  }

  backend "local" {
    path = "terraform.tfstate"
  }
}

# Apply this stack first. The k3s stack then uses the VNet bridge (network.vnet_id in global_vars.yml) and the node subnet.

locals {
  common = yamldecode(file("${path.module}/../../../global_vars.yml"))

  # Proxmox API base URL (bpg provider expects endpoint without /api2/json)
  proxmox_endpoint = trimsuffix(trimsuffix(var.proxmox_api_url, "/"), "/api2/json")
}
