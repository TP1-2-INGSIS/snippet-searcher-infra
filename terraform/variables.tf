variable "subscription_id" {
  description = "ID de la suscripcion de Azure donde se crean las VMs (az account show --query id -o tsv)."
  type        = string
}

variable "location" {
  description = "Region de Azure. Las suscripciones de estudiante solo permiten algunas: si falla con RequestDisallowedByPolicy, probar otra."
  type        = string
  default     = "eastus2"
}

variable "resource_group_name" {
  description = "Resource group donde va todo (se crea)."
  type        = string
  default     = "snippet-searcher-rg"
}

variable "name_prefix" {
  description = "Prefijo de los nombres de los recursos."
  type        = string
  default     = "snippet-searcher"
}

variable "admin_username" {
  description = "Usuario Linux de las VMs. Es el DEPLOY_USER de GitHub: el workflow de deploy entra por SSH con este usuario."
  type        = string
  default     = "deploy"

  validation {
    condition     = can(regex("^[a-z_][a-z0-9_-]*$", var.admin_username)) && !contains(["admin", "administrator", "root", "user", "guest", "test"], var.admin_username)
    error_message = "Usuario Linux valido (minusculas, digitos, _ o -), distinto de admin/root (Azure los rechaza)."
  }
}

variable "admin_ssh_public_key_path" {
  description = "Clave publica SSH personal (la tuya) que se agrega a las VMs, ademas de la clave de deploy que genera Terraform."
  type        = string
  default     = "~/.ssh/id_ed25519.pub"
}

variable "repo_url" {
  description = "Repo de infra que se clona en cada VM."
  type        = string
  default     = "https://github.com/TP1-2-INGSIS/snippet-searcher-infra.git"

  validation {
    condition     = !strcontains(var.repo_url, "'")
    error_message = "No puede tener comillas simples (se escribe en un archivo que se carga como shell)."
  }
}

variable "environments" {
  description = <<-EOT
    Una VM por ambiente. Por ambiente:
      vm_size        tamanio de la VM (el stack corre 5 JVM + 3 Postgres + Redis: B2s es el minimo razonable).
      branch         branch del repo de infra que usa la VM (dev -> dev, prod -> main).
      env_file       .env YA COMPLETO para esa VM (path relativo a terraform/). null = la VM queda sin
                     .env y hay que copiarlo y correr el bootstrap a mano (ver terraform/README.md).
      duckdns_domain subdominio de DuckDNS sin ".duckdns.org" (p. ej. "grupo-dev"); null = no se actualiza.
      blob_storage   true = crea un storage account real para los snippets y pisa
                     AZURE_STORAGE_CONNECTION_STRING en el .env (prod). false = usa Azurite (dev).
  EOT
  type = map(object({
    vm_size        = string
    branch         = string
    env_file       = optional(string)
    duckdns_domain = optional(string)
    blob_storage   = optional(bool, false)
    os_disk_gb     = optional(number, 64)
  }))
  default = {
    dev = {
      vm_size  = "Standard_B2s"
      branch   = "dev"
      env_file = "../.env.dev"
    }
    prod = {
      vm_size      = "Standard_B2s"
      branch       = "main"
      env_file     = "../.env.prod"
      blob_storage = true
    }
  }

  validation {
    condition     = alltrue([for k, _ in var.environments : contains(["dev", "prod"], k)])
    error_message = "Los ambientes tienen que llamarse dev o prod (los usan NR_ENV y los secrets DEV_HOST/PROD_HOST)."
  }
}

variable "duckdns_token" {
  description = "Token de DuckDNS (duckdns.org, arriba de todo). Con el, cada VM apunta su subdominio a su IP y pide el certificado sola. null = hacerlo a mano."
  type        = string
  default     = null
  sensitive   = true

  validation {
    condition     = var.duckdns_token == null || !strcontains(coalesce(var.duckdns_token, "x"), "'")
    error_message = "No puede tener comillas simples (se escribe en un archivo que se carga como shell)."
  }
}

variable "ghcr_username" {
  description = "Usuario de GitHub para docker login en ghcr.io. null = no se hace login (alcanza si las imagenes son publicas)."
  type        = string
  default     = null

  validation {
    condition     = var.ghcr_username == null || !strcontains(coalesce(var.ghcr_username, "x"), "'")
    error_message = "No puede tener comillas simples (se escribe en un archivo que se carga como shell)."
  }
}

variable "ghcr_token" {
  description = "PAT (classic) con read:packages para ghcr.io."
  type        = string
  default     = null
  sensitive   = true

  validation {
    condition     = var.ghcr_token == null || !strcontains(coalesce(var.ghcr_token, "x"), "'")
    error_message = "No puede tener comillas simples (se escribe en un archivo que se carga como shell)."
  }
}

variable "ssh_allowed_cidrs" {
  description = "Origenes permitidos para SSH (22). Tiene que incluir a los runners de GitHub Actions, por eso el default es abierto (solo entra con clave)."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}
