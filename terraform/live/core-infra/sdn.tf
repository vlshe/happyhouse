resource "proxmox_virtual_environment_sdn_zone_vlan" "k3s" {
  id     = "k3s"
  bridge = "vmbr0"
  nodes  = [var.proxmox_sdn_node]
}

resource "proxmox_virtual_environment_sdn_vnet" "k3s" {
  id    = local.common.network.vnet_id
  zone  = proxmox_virtual_environment_sdn_zone_vlan.k3s.id
  tag   = local.common.network.vlan_tag
  alias = "K3s cluster ${replace(local.common.network.node_subnet, "/", "-")} VLAN ${local.common.network.vlan_tag}"
}

resource "proxmox_virtual_environment_sdn_subnet" "k3s" {
  vnet    = proxmox_virtual_environment_sdn_vnet.k3s.id
  cidr    = local.common.network.node_subnet
  gateway = local.common.network.gateway_ip
  snat    = false # Gateway is external (Ubiquiti)
}

# Proxmox requires an explicit "apply" after SDN zone/vnet creation to render
# the Linux bridges to the OS. This triggers it via the Proxmox REST API and
# waits for the async task to complete before proceeding.
resource "terraform_data" "sdn_apply" {
  triggers_replace = [
    sha256(jsonencode(proxmox_virtual_environment_sdn_zone_vlan.k3s)),
    sha256(jsonencode(proxmox_virtual_environment_sdn_vnet.k3s)),
    sha256(jsonencode(proxmox_virtual_environment_sdn_subnet.k3s)),
  ]

  depends_on = [
    proxmox_virtual_environment_sdn_zone_vlan.k3s,
    proxmox_virtual_environment_sdn_vnet.k3s,
    proxmox_virtual_environment_sdn_subnet.k3s,
  ]

  provisioner "local-exec" {
    # The token reaches the shell through the environment, not through the command text.
    environment = {
      ENDPOINT        = local.proxmox_endpoint
      PVE_TOKEN_ID    = var.proxmox_api_token_id
      PVE_TOKEN_VALUE = var.proxmox_api_token_secret
      PVE_NODE        = var.proxmox_sdn_node
    }

    command = <<-EOT
      set -e
      AUTH="PVEAPIToken=$PVE_TOKEN_ID=$PVE_TOKEN_VALUE"

      # Trigger the SDN reload and capture the UPID
      UPID=$(curl -k -s -X PUT \
        -H "Authorization: $AUTH" \
        "$ENDPOINT/api2/json/cluster/sdn" | \
        python3 -c "import sys,json; print(json.load(sys.stdin)['data'])")

      echo "SDN reload triggered. UPID: $UPID"

      # URL-encode the UPID (replace : with %3A)
      UPID_ENC=$(python3 -c "import urllib.parse, sys; print(urllib.parse.quote(sys.argv[1]))" "$UPID")

      # Poll until the task finishes
      for i in $(seq 1 30); do
        STATUS=$(curl -k -s -H "Authorization: $AUTH" \
          "$ENDPOINT/api2/json/nodes/$PVE_NODE/tasks/$UPID_ENC/status" | \
          python3 -c "import sys,json; d=json.load(sys.stdin)['data']; print(d.get('exitstatus', d.get('status', 'running')))")
        echo "  Poll $i: $STATUS"
        if [ "$STATUS" = "OK" ]; then
          echo "SDN reload complete!"
          sleep 5  # Allow kernel to fully propagate the new bridge
          exit 0
        fi
        if [ "$STATUS" != "running" ] && [ "$STATUS" != "unknown" ]; then
          echo "SDN reload failed with status: $STATUS"
          exit 1
        fi
        sleep 3
      done

      echo "Timed out waiting for SDN reload"
      exit 1
    EOT
  }
}
