# Bridge name for VMs: in Proxmox SDN the bridge equals the VNet ID.
# The k3s stack takes the bridge, the subnet, and the gateway from global_vars.yml.

output "sdn_k3s_zone" {
  description = "SDN zone id for K3s."
  value       = proxmox_virtual_environment_sdn_zone_vlan.k3s.id
}

output "sdn_k3s_vnet" {
  description = "SDN VNet name for K3s."
  value       = proxmox_virtual_environment_sdn_vnet.k3s.id
}

output "sdn_k3s_subnet_hint" {
  description = "Use 10.0.3.x for K3s nodes. bridge = 'k3snet' (VNet ID), gw = 10.0.3.1."
  value       = "10.0.3.0/24, gw 10.0.3.1, bridge = k3snet"
}
