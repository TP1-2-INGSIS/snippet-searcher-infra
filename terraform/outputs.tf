output "vms" {
  description = "IP publica, dominio y comando SSH de cada VM."
  value = {
    for k, e in var.environments : k => {
      public_ip = azurerm_public_ip.vm[k].ip_address
      domain    = e.duckdns_domain == null ? null : "${e.duckdns_domain}.duckdns.org"
      ssh       = "ssh ${var.admin_username}@${azurerm_public_ip.vm[k].ip_address}"
    }
  }
}

output "deploy_user" {
  description = "Secret DEPLOY_USER."
  value       = var.admin_username
}

output "host_secrets" {
  description = "Secrets DEV_HOST / PROD_HOST."
  value       = { for k, _ in var.environments : "${upper(k)}_HOST" => azurerm_public_ip.vm[k].ip_address }
}

output "known_hosts" {
  description = "Secret DEPLOY_KNOWN_HOSTS: host keys fijas de las VMs (por IP y por dominio)."
  value = join("\n", [
    for k, e in var.environments : "${join(",", compact([
      azurerm_public_ip.vm[k].ip_address,
      e.duckdns_domain == null ? "" : "${e.duckdns_domain}.duckdns.org",
    ]))} ${trimspace(tls_private_key.host[k].public_key_openssh)}"
  ])
}

output "deploy_ssh_private_key" {
  description = "Secret DEPLOY_SSH_KEY (terraform output -raw deploy_ssh_private_key)."
  value       = tls_private_key.deploy.private_key_openssh
  sensitive   = true
}

output "storage_connection_string" {
  description = "Connection string del storage account de blobs (ya se escribe sola en el .env de prod)."
  value       = local.blob_connection_string
  sensitive   = true
}
