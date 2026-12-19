variable "storage_box_id" {
  type        = number
  description = "Hetzner Storage Box numeric ID."
}

variable "name" {
  type        = string
  description = "Short sub-account name (e.g. vaultwarden, vikunja)."
}

variable "home_directory" {
  type        = string
  description = "Home directory relative to the Storage Box root, without leading or trailing slashes (e.g. vaultwarden)."
}

variable "description" {
  type        = string
  default     = ""
  description = "Description shown in Hetzner Console."
}

variable "samba_enabled" {
  type    = bool
  default = true
}

variable "ssh_enabled" {
  type    = bool
  default = false
}

variable "webdav_enabled" {
  type    = bool
  default = false
}

variable "reachable_externally" {
  type    = bool
  default = true
}

variable "readonly" {
  type    = bool
  default = false
}

variable "import_id" {
  type        = string
  default     = ""
  description = "Optional existing sub-account import ID (<storage_box_id>/<subaccount_id>) to adopt or re-import on rebuild."
}
