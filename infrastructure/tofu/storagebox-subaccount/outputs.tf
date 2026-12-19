output "id" {
  value = tostring(hcloud_storage_box_subaccount.this.id)
}

output "username" {
  value = hcloud_storage_box_subaccount.this.username
}

output "password" {
  value     = random_password.subaccount.result
  sensitive = true
}

output "server" {
  value = hcloud_storage_box_subaccount.this.server
}

output "source" {
  value = "//${hcloud_storage_box_subaccount.this.server}/${hcloud_storage_box_subaccount.this.username}"
}
