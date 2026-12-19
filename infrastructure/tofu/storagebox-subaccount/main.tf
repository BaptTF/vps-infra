import {
  for_each = var.import_id != "" ? toset([var.import_id]) : toset([])
  to       = hcloud_storage_box_subaccount.this
  id       = each.value
}

resource "random_password" "subaccount" {
  length           = 32
  special          = true
  override_special = "-_=+@#"
  min_upper        = 2
  min_lower        = 2
  min_numeric      = 2
  min_special      = 2
}

resource "hcloud_storage_box_subaccount" "this" {
  storage_box_id = var.storage_box_id
  name           = var.name
  home_directory = var.home_directory
  password       = random_password.subaccount.result
  description    = var.description != "" ? var.description : "Managed by Flux tofu-controller (${var.name})"

  access_settings = {
    samba_enabled        = var.samba_enabled
    ssh_enabled          = var.ssh_enabled
    webdav_enabled       = var.webdav_enabled
    reachable_externally = var.reachable_externally
    readonly             = var.readonly
  }

  labels = {
    managed-by = "tofu-controller"
    app        = var.name
  }
}
