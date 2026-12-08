variable "proxmox_api_url" {
  description = "Proxmox API base URL (e.g. https://pve.example.com:8006). For bpg, do not include /api2/json."
  type        = string
}

variable "proxmox_api_token_id" {
  description = "Proxmox API token ID (e.g. user@realm!tokenname)."
  type        = string
  sensitive   = true
}

variable "proxmox_api_token_secret" {
  description = "Proxmox API token secret. Prefer env: TF_VAR_proxmox_api_token_secret."
  type        = string
  sensitive   = true
}

variable "proxmox_tls_insecure" {
  description = "Skip TLS verification for Proxmox API. Set to false in production."
  type        = bool
  default     = true
}

variable "proxmox_sdn_node" {
  description = "Proxmox node name where the SDN zone is deployed (e.g. pve). Must match your target_node in k3s."
  type        = string
}

variable "proxmox_host_ip" {
  description = "IP address of the Proxmox host, used for SSH-based operations."
  type        = string
}

variable "ciuser" {
  description = "Default SSH user for the Proxmox host (e.g., root)."
  type        = string
}
