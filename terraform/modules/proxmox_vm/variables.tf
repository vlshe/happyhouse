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
}

variable "proxmox" {
  description = "Proxmox target node, bridge, storage, and network (gw, cidr_bits, subnet_base)."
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
}

variable "clone_template_id" {
  description = "Proxmox VM ID of the template to clone."
  type        = number
  default     = 9001
}

variable "disk_size_gb" {
  description = "Size in GB for the primary disk."
  type        = number
  default     = 32
}

variable "ciuser" {
  description = "Cloud-init default username."
  type        = string
  default     = "ukube"
}

variable "cipassword" {
  description = "Cloud-init user password."
  type        = string
  sensitive   = true
}

variable "sshkeys" {
  description = "SSH public key string for cloud-init."
  type        = string
}
