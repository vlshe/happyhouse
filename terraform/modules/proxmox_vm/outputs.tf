output "vm_ids" {
  description = "Map of instance key to numeric Proxmox VM ID."
  value       = { for k, v in proxmox_virtual_environment_vm.vm : k => v.vm_id }
}

output "vm_names" {
  description = "List of VM names for Ansible or other automation."
  value       = [for v in proxmox_virtual_environment_vm.vm : v.name]
}

output "vm_ips" {
  description = "List of VM IP addresses (derived from node_groups ip_start + idx)."
  value = [
    for inst in local.instances :
    "${var.proxmox.subnet_base}${inst.cfg.ip_start + inst.idx}"
  ]
}

output "vm_name_to_ip" {
  description = "Map of VM name to IP for inventory generation."
  value = {
    for inst in local.instances :
    "${inst.cfg.prefix}-${inst.idx + 1}" => "${var.proxmox.subnet_base}${inst.cfg.ip_start + inst.idx}"
  }
}

output "vm_name_to_role" {
  description = "Map of VM name to role (e.g. server, agent)."
  value = {
    for inst in local.instances :
    "${inst.cfg.prefix}-${inst.idx + 1}" => inst.role
  }
}
