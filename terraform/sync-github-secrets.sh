#!/usr/bin/env bash
# Sube a los secrets de organizacion de GitHub lo que el deploy necesita para llegar a las VMs
# nuevas: DEPLOY_SSH_KEY, DEPLOY_USER, DEPLOY_KNOWN_HOSTS y DEV_HOST / PROD_HOST.
# Los valores salen de `terraform output` (correrlo despues de `terraform apply`).
#
# Uso (desde terraform/, con gh logueado como admin de la org):
#   ./sync-github-secrets.sh [--dry-run] [org]        # org por defecto: TP1-2-INGSIS
#
# Si el secret ya existe, conserva su visibilidad (all / private / selected con los mismos repos),
# asi no se le corta el acceso a los repos de los servicios. Si no existe, lo crea con
# visibilidad "all". Nunca imprime los valores.
set -euo pipefail

DRY_RUN=0
ORG=TP1-2-INGSIS
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    -*) echo "Opcion desconocida: $arg" >&2; exit 2 ;;
    *) ORG="$arg" ;;
  esac
done

cd "$(dirname "$0")"
command -v gh >/dev/null || { echo "ERROR: falta gh (GitHub CLI)" >&2; exit 1; }
command -v terraform >/dev/null || { echo "ERROR: falta terraform" >&2; exit 1; }

set_org_secret() {
  local name="$1" value="$2" visibility repos="" args
  [ -n "$value" ] || { echo "ERROR: $name vacio" >&2; exit 1; }
  visibility="$(gh api "orgs/$ORG/actions/secrets/$name" --jq .visibility 2>/dev/null || echo all)"
  args=(--org "$ORG" --visibility "$visibility")
  if [ "$visibility" = selected ]; then
    repos="$(gh api --paginate "orgs/$ORG/actions/secrets/$name/repositories" \
      --jq '.repositories[].name' | paste -sd, -)"
    args+=(--repos "$repos")
  fi
  if [ "$DRY_RUN" = 1 ]; then
    echo "[dry-run] $name (visibilidad: $visibility${repos:+, repos: $repos})"
  else
    printf '%s' "$value" | gh secret set "$name" "${args[@]}"
    echo "OK: $name (visibilidad: $visibility${repos:+, repos: $repos})"
  fi
}

set_org_secret DEPLOY_SSH_KEY "$(terraform output -raw deploy_ssh_private_key)"
set_org_secret DEPLOY_USER "$(terraform output -raw deploy_user)"
set_org_secret DEPLOY_KNOWN_HOSTS "$(terraform output -raw known_hosts)"

# host_secrets es {"DEV_HOST":"<ip>","PROD_HOST":"<ip>"}: solo IPs, alcanza con tr/sed (sin jq).
hosts="$(terraform output -json host_secrets | tr -d '{}" \r\n' | tr ',' '\n' | sed 's/:/\t/')"
while IFS=$'\t' read -r name value; do
  [ -n "$name" ] && set_org_secret "$name" "$value"
done <<< "$hosts"
