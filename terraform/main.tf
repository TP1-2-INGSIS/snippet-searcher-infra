locals {
  # Clave publica personal: admite "~/" en el path.
  admin_ssh_public_key = trimspace(file(pathexpand(var.admin_ssh_public_key_path)))

  # Solo el ambiente con blob_storage = true (prod) usa el storage account real.
  blob_envs = [for k, e in var.environments : k if e.blob_storage]

  # Sin "\r": en Windows git puede dejar los archivos con CRLF y bash en la VM no los soporta.
  bootstrap_script = replace(file("${path.module}/../scripts/bootstrap-vm.sh"), "\r", "")

  tags = {
    project    = "snippet-searcher"
    managed_by = "terraform"
  }
}

resource "azurerm_resource_group" "main" {
  name     = var.resource_group_name
  location = var.location
  tags     = local.tags
}

# --- Claves generadas por Terraform -------------------------------------------------------------

# Clave de deploy: la publica va a authorized_keys de todas las VMs y la privada al secret de
# organizacion DEPLOY_SSH_KEY (terraform/sync-github-secrets.sh). La usan este repo y el CD de
# cada servicio.
resource "tls_private_key" "deploy" {
  algorithm = "ED25519"
}

# Host key SSH fija por VM: asi DEPLOY_KNOWN_HOSTS se conoce sin hacer ssh-keyscan (sin MITM).
resource "tls_private_key" "host" {
  for_each  = var.environments
  algorithm = "ED25519"
}

# --- Red ----------------------------------------------------------------------------------------

resource "azurerm_virtual_network" "main" {
  name                = "${var.name_prefix}-vnet"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  address_space       = ["10.20.0.0/16"]
  tags                = local.tags
}

resource "azurerm_subnet" "vms" {
  name                 = "vms"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = ["10.20.1.0/24"]
}

resource "azurerm_network_security_group" "vms" {
  name                = "${var.name_prefix}-nsg"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  tags                = local.tags

  security_rule {
    name                       = "ssh"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "22"
    source_address_prefixes    = var.ssh_allowed_cidrs
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "http-https"
    priority                   = 110
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_ranges    = ["80", "443"]
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }
}

resource "azurerm_subnet_network_security_group_association" "vms" {
  subnet_id                 = azurerm_subnet.vms.id
  network_security_group_id = azurerm_network_security_group.vms.id
}

resource "azurerm_public_ip" "vm" {
  for_each            = var.environments
  name                = "${var.name_prefix}-${each.key}-ip"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = merge(local.tags, { environment = each.key })
}

resource "azurerm_network_interface" "vm" {
  for_each            = var.environments
  name                = "${var.name_prefix}-${each.key}-nic"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  tags                = merge(local.tags, { environment = each.key })

  ip_configuration {
    name                          = "primary"
    subnet_id                     = azurerm_subnet.vms.id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = azurerm_public_ip.vm[each.key].id
  }
}

# --- Blob storage (prod) ------------------------------------------------------------------------

resource "random_string" "storage_suffix" {
  length  = 6
  upper   = false
  special = false
}

resource "azurerm_storage_account" "blobs" {
  count                           = length(local.blob_envs) > 0 ? 1 : 0
  name                            = "snippetsearch${random_string.storage_suffix.result}"
  location                        = azurerm_resource_group.main.location
  resource_group_name             = azurerm_resource_group.main.name
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  min_tls_version                 = "TLS1_2"
  allow_nested_items_to_be_public = false
  tags                            = local.tags
}

resource "azurerm_storage_container" "snippets" {
  count                 = length(local.blob_envs) > 0 ? 1 : 0
  name                  = "snippets"
  storage_account_id    = azurerm_storage_account.blobs[0].id
  container_access_type = "private"
}

# --- VMs ----------------------------------------------------------------------------------------

locals {
  # .env de cada VM: el archivo local (si hay) + la connection string real en los ambientes con
  # blob_storage. Como el .env se carga como shell, la ultima asignacion gana.
  blob_connection_string = try(azurerm_storage_account.blobs[0].primary_connection_string, "")

  env_content = {
    for k, e in var.environments : k => (
      e.env_file == null ? "" : join("\n", compact([
        trimspace(replace(file("${path.module}/${e.env_file}"), "\r", "")),
        e.blob_storage ? "\n# Agregado por terraform/: storage account real de este ambiente" : "",
        e.blob_storage ? "AZURE_STORAGE_CONNECTION_STRING='${local.blob_connection_string}'" : "",
        e.blob_storage ? "AZURE_STORAGE_CONTAINER='snippets'" : "",
      ]))
    )
  }

  # Variables que lee scripts/bootstrap-vm.sh (/etc/snippet-searcher/bootstrap.conf). Se carga
  # como shell: las variables de entrada no admiten comillas simples (ver validaciones).
  bootstrap_conf = {
    for k, e in var.environments : k => <<-EOT
      DEPLOY_USER='${var.admin_username}'
      TARGET_ENV='${k}'
      BRANCH='${e.branch}'
      REPO_URL='${var.repo_url}'
      PUBLIC_IP='${azurerm_public_ip.vm[k].ip_address}'
      DUCKDNS_DOMAIN='${e.duckdns_domain == null ? "" : e.duckdns_domain}'
      DUCKDNS_TOKEN='${var.duckdns_token == null ? "" : var.duckdns_token}'
      GHCR_USERNAME='${var.ghcr_username == null ? "" : var.ghcr_username}'
      GHCR_TOKEN='${var.ghcr_token == null ? "" : var.ghcr_token}'
    EOT
  }
}

resource "azurerm_linux_virtual_machine" "vm" {
  for_each            = var.environments
  name                = "${var.name_prefix}-${each.key}"
  computer_name       = "${var.name_prefix}-${each.key}"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  size                = each.value.vm_size
  admin_username      = var.admin_username

  network_interface_ids = [azurerm_network_interface.vm[each.key].id]

  disable_password_authentication = true

  admin_ssh_key {
    username   = var.admin_username
    public_key = local.admin_ssh_public_key
  }

  admin_ssh_key {
    username   = var.admin_username
    public_key = trimspace(tls_private_key.deploy.public_key_openssh)
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "StandardSSD_LRS"
    disk_size_gb         = each.value.os_disk_gb
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "ubuntu-24_04-lts"
    sku       = "server"
    version   = "latest"
  }

  custom_data = base64encode(templatefile("${path.module}/cloud-init.yaml.tftpl", {
    host_private_key = tls_private_key.host[each.key].private_key_openssh
    host_public_key  = trimspace(tls_private_key.host[each.key].public_key_openssh)
    bootstrap_script = local.bootstrap_script
    bootstrap_conf   = local.bootstrap_conf[each.key]
    env_content      = local.env_content[each.key]
  }))

  # Cambiar el .env o el script despues de crear la VM NO la recrea: el cloud-init corre una sola
  # vez. Para cambiar el .env de una VM viva, editarlo por SSH (ver terraform/README.md).
  lifecycle {
    ignore_changes = [custom_data]
  }

  tags = merge(local.tags, { environment = each.key })

  depends_on = [azurerm_subnet_network_security_group_association.vms]
}
