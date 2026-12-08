output "vm_names" {
  description = "List of K3s node VM names (for Ansible inventory or scripts)."
  value       = module.k3s_nodes.vm_names
}

output "vm_ips" {
  description = "List of K3s node IP addresses."
  value       = module.k3s_nodes.vm_ips
}

output "vm_name_to_ip" {
  description = "Map of VM name to IP for dynamic inventory."
  value       = module.k3s_nodes.vm_name_to_ip
}

output "vm_name_to_role" {
  description = "Map of VM name to role (server vs agent)."
  value       = module.k3s_nodes.vm_name_to_role
}

output "vm_ids" {
  description = "Map of instance key to Proxmox VM id."
  value       = module.k3s_nodes.vm_ids
  sensitive   = false
}

# Handoff: Generate a file for Ansible and Helm to use
resource "local_file" "ansible_inventory_vars" {
  content = yamlencode({
    # Fixed vars from SSoT (Mapped to Ansible names)
    nfs_server_ip          = local.common.omv_ip
    nfs_appdata_share_path = local.common.nfs_appdata_share_path
    cluster_name           = local.common.cluster_name
    kube_vip_ip            = local.common.network.kube_vip_ip
    api_endpoint           = local.common.network.kube_vip_ip # API endpoint is the VIP
    k3s_version            = local.common.k3s.version
    token                  = var.k3s_token
    kube_vip_version       = local.common.versions.kube_vip
    kube_vip_interface     = local.common.network.interface

    # Dynamic vars from Terraform
    node_ips      = module.k3s_nodes.vm_ips
    vm_name_to_ip = module.k3s_nodes.vm_name_to_ip
  })
  filename = "${path.module}/../../../ansible/k3s-ansible/vars/generated_vars.yml"
}
