# Terraform: VMs de dev y prod en Azure

Recrea desde cero la infraestructura de Azure del runbook del README (pasos 0 a 7) para que
cualquiera del equipo con una suscripción activa la levante en unos 10 minutos:

| Recurso | Detalle |
|---|---|
| Resource group, VNet, subnet, NSG | Entrada TCP 22, 80 y 443 |
| Una VM por ambiente (`dev`, `prod`) | Ubuntu 24.04, `Standard_B2s`, disco de 64 GB, IP pública estática |
| Storage account + container `snippets` | Solo para prod (`blob_storage = true`); dev usa Azurite |
| Clave SSH de deploy | La genera Terraform; la privada va al secret `DEPLOY_SSH_KEY` |
| Host key SSH de cada VM | La genera Terraform, así `DEPLOY_KNOWN_HOSTS` se conoce sin hacer `ssh-keyscan` |

Al arrancar, cada VM corre [`scripts/bootstrap-vm.sh`](../scripts/bootstrap-vm.sh) por cloud-init. El script:

1. crea el swap e instala Docker y Swarm;
2. clona este repo en el branch del ambiente;
3. instala el `.env`, genera el token interno y hace login en GHCR;
4. apunta DuckDNS a la IP de la VM;
5. instala el agente de New Relic;
6. pide el certificado con `init-letsencrypt.sh` y despliega con `stack-deploy.sh`.

## Requisitos

- [Terraform](https://developer.hashicorp.com/terraform/install) >= 1.5 y [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli), logueado con `az login`.
- Una clave SSH personal: `ssh-keygen -t ed25519` (por defecto se usa `~/.ssh/id_ed25519.pub`).
- `gh` logueado como admin de la org, para `sync-github-secrets.sh`.

## Uso

```sh
cd terraform
cp terraform.tfvars.example terraform.tfvars   # completar subscription_id, dominios DuckDNS, tokens
cp ../.env.dev.example  ../.env.dev            # completar (Auth0, DB, New Relic...); valores entre comillas simples
cp ../.env.prod.example ../.env.prod           # AZURE_STORAGE_CONNECTION_STRING la pone Terraform
terraform init
terraform apply
./sync-github-secrets.sh                       # DEPLOY_SSH_KEY, DEPLOY_USER, DEPLOY_KNOWN_HOSTS, DEV_HOST, PROD_HOST
```

`.env.dev`, `.env.prod`, `terraform.tfvars` y el state están en `.gitignore`. **El state tiene
secretos** (la clave de deploy, la connection string y el `.env` dentro de `custom_data`): no se
commitea ni se comparte. Lo tiene quien hizo el `apply`.

Seguir el bootstrap en la VM:

```sh
ssh deploy@<ip>            # terraform output vms
sudo tail -f /var/log/snippet-searcher-bootstrap.log
docker stack services snippet-searcher
```

## Pasos que siguen siendo manuales

- **Auth0**: si cambian los dominios, agregarlos a *Allowed Callback/Logout URLs* y *Web Origins* (paso 8 del README).
- **Sin `duckdns_token`**: apuntar a mano `<grupo>-dev` y `<grupo>-prod` a las IPs de `terraform output vms` y volver a correr `sudo /usr/local/sbin/bootstrap-vm.sh` en cada VM.
- **Datos**: las bases arrancan vacías (las migraciones crean el esquema). Para traer datos de una VM anterior, restaurar un `pg_dump` en cada `*-db`.

## Cosas a saber

- **Región**: las suscripciones de estudiante solo permiten algunas regiones y tienen cuota de vCPU (dos `B2s` usan 4). Si el `apply` falla con `RequestDisallowedByPolicy` o por cuota, cambiar `location`.
- **El cloud-init corre una sola vez.** Cambiar el `.env` local o el script después de crear la VM no la recrea (`ignore_changes = [custom_data]`). Para cambiar el `.env` de una VM que ya está corriendo, editarlo por SSH y redesplegar. Para empezar de cero, usar `terraform apply -replace='azurerm_linux_virtual_machine.vm["dev"]'`.
- **El bootstrap es idempotente**: si algo falló (DNS, imágenes), se arregla y se vuelve a correr `sudo /usr/local/sbin/bootstrap-vm.sh`. Nunca pisa un `.env` que ya está en la VM.
- **Para borrar todo**: `terraform destroy`. También borra el storage account con los blobs de prod.
