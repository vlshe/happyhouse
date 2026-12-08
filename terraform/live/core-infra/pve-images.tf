# Automates the creation of the Debian 12 Cloud-Init template (VM 9001)
# on the Proxmox host. Re-runs if the script content changes.
resource "terraform_data" "k3s_template" {
  triggers_replace = [
    sha256(file("${path.module}/../../scripts/create-k3s-template.sh"))
  ]

  depends_on = [terraform_data.sdn_apply]

  connection {
    type  = "ssh"
    user  = var.ciuser
    host  = var.proxmox_host_ip
    agent = true
  }

  provisioner "file" {
    source      = "${path.module}/../../scripts/create-k3s-template.sh"
    destination = "/tmp/create-k3s-template.sh"
  }

  provisioner "remote-exec" {
    inline = [
      "chmod +x /tmp/create-k3s-template.sh",
      "/tmp/create-k3s-template.sh"
    ]
  }
}
