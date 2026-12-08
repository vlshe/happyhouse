resource "proxmox_virtual_environment_cluster_firewall" "cluster" {
  enabled = true
}

resource "proxmox_virtual_environment_firewall_rules" "cluster" {
  # No node_name or vm_id means cluster-level rules

  # Management Access: Prevent lockout by allowing traffic from the management network
  rule {
    action  = "ACCEPT"
    enabled = true
    type    = "in"
    source  = "10.0.0.0/16"
    comment = "Allow all traffic from management and home subnets"
  }

  # SDN Traffic: Allow all traffic into and out of the K3s SDN subnet
  rule {
    action  = "ACCEPT"
    enabled = true
    type    = "in"
    dest    = local.common.network.node_subnet
    comment = "Allow all traffic into K3s SDN subnet"
  }

  rule {
    action  = "ACCEPT"
    enabled = true
    type    = "out"
    source  = local.common.network.node_subnet
    comment = "Allow all traffic from K3s SDN subnet"
  }
}
