variable "proxmox_api_url" {
  description = "Proxmox API base URL (e.g. https://pve.example.com:8006). For bpg, do not include /api2/json."
  type        = string
}

variable "proxmox_api_token_id" {
  description = "Proxmox API token ID."
  type        = string
  sensitive   = true
}

variable "proxmox_api_token_secret" {
  description = "Proxmox API token secret. Prefer env: TF_VAR_proxmox_api_token_secret."
  type        = string
  sensitive   = true
}

variable "proxmox_tls_insecure" {
  description = "Skip TLS verification for Proxmox API. Set to true only for dev with self-signed certs."
  type        = bool
  default     = true
}

variable "proxmox_sdn_node" {
  description = "Shared Proxmox node name from global.tfvars. Used as fallback when proxmox.target_node is empty."
  type        = string
  default     = ""
}

variable "proxmox_host_ip" {
  description = "Shared Proxmox host IP from global.tfvars (consumed by core-infra SSH steps)."
  type        = string
  default     = ""
}

# --- VM / cloud-init ---
variable "vm_password" {
  description = "Password for the cloud-init default user (ciuser)."
  type        = string
  sensitive   = true
}

# --- K3s ---
variable "k3s_token" {
  description = "K3s cluster join token. Supply it through the environment: TF_VAR_k3s_token."
  type        = string
  sensitive   = true
}

variable "ssh_public_key" {
  description = "SSH public key string for cloud-init. For multiple PCs, separate the keys with \\n (newlines) in the variable."
  type        = string
}

variable "node_groups" {
  description = "Per-role VM settings: count, prefix, cores, memory_mb, memory_min_mb, ip_start (last octet)."
  type = map(object({
    count         = number
    prefix        = string
    cores         = number
    memory_mb     = number
    memory_min_mb = optional(number)
    ip_start      = number
    disk_size_gb  = optional(number)
  }))
  default = {
    server = {
      count     = 1
      prefix    = "k3s-server"
      cores     = 2
      memory_mb = 2048
      ip_start  = 21
    }
    agent = {
      count     = 1
      prefix    = "k3s-agent"
      cores     = 2
      memory_mb = 2048
      ip_start  = 31
    }
  }
}

variable "proxmox" {
  description = "Proxmox target node, bridge, storage, and network settings."
  type = object({
    target_node = string
    bridge      = string
    storage     = string
    gw_ip       = string
    cidr_bits   = number
    subnet_base = string
    dns_servers = optional(list(string))
    dns_domain  = optional(string)
  })
  default = {
    target_node = ""       # Set proxmox.target_node in terraform.tfvars
    bridge      = "k3snet" # SDN VNet ID from core-infra (becomes the Linux bridge name)
    storage     = "local-lvm"
    gw_ip       = "10.0.3.1"
    cidr_bits   = 24
    subnet_base = "10.0.3."
  }
}

variable "clone_template_id" {
  description = "Proxmox VM ID of the template to clone."
  type        = number
  default     = 9001
}

variable "disk_size_gb" {
  description = "Primary disk size in GB per VM."
  type        = number
  default     = 32
}

variable "ciuser" {
  description = "Cloud-init default username."
  type        = string
  default     = "root"
}
