#!/usr/bin/env bash
# Prepara una VM Ubuntu nueva para el stack (pasos 1 a 6 del runbook del README): swap, Docker,
# Swarm, clon del repo, .env, token interno, login en GHCR, DuckDNS, agente de New Relic,
# certificado HTTPS y primer deploy.
#
# Lo corre cloud-init como root al crear la VM con terraform/ (ver terraform/README.md). Es
# idempotente: si algo fallo (p. ej. DuckDNS todavia no resolvia), se arregla y se vuelve a correr:
#   sudo /usr/local/sbin/bootstrap-vm.sh
#
# Lee /etc/snippet-searcher/bootstrap.conf (lo escribe Terraform):
#   DEPLOY_USER TARGET_ENV BRANCH REPO_URL PUBLIC_IP DUCKDNS_DOMAIN DUCKDNS_TOKEN GHCR_USERNAME GHCR_TOKEN
# y, si existe, /etc/snippet-searcher/env: el .env de la VM. Nunca pisa un .env que ya este en el repo.
set -euo pipefail

CONF=/etc/snippet-searcher/bootstrap.conf
ENV_SOURCE=/etc/snippet-searcher/env

die() { echo "ERROR: $*" >&2; exit 1; }
info() { echo "==> $*"; }
warn() { echo "AVISO: $*" >&2; }

[ "$(id -u)" -eq 0 ] || die "correrlo como root (sudo $0)"
[ -f "$CONF" ] || die "no existe $CONF"
# shellcheck disable=SC1090
. "$CONF"
for v in DEPLOY_USER TARGET_ENV BRANCH REPO_URL; do
  [ -n "${!v:-}" ] || die "$v vacio en $CONF"
done

HOME_DIR="$(getent passwd "$DEPLOY_USER" | cut -d: -f6)"
[ -n "$HOME_DIR" ] || die "no existe el usuario $DEPLOY_USER"
REPO_DIR="$HOME_DIR/snippet-searcher-infra"

# Corre un comando como DEPLOY_USER en un login shell (toma el grupo docker recien agregado).
as_user() { runuser -l "$DEPLOY_USER" -c "$1"; }

info "Bootstrap de la VM de $TARGET_ENV ($(date -Is))"

# --- 1. Swap (la VM tiene poca RAM y corre varias JVM) ------------------------------------------
if ! swapon --show | grep -q '^/swapfile'; then
  info "Creando swap de 2G"
  [ -f /swapfile ] || fallocate -l 2G /swapfile
  chmod 600 /swapfile
  mkswap /swapfile >/dev/null
  swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

# --- 2. Docker y Swarm ---------------------------------------------------------------------------
if ! command -v docker >/dev/null 2>&1; then
  info "Instalando Docker"
  curl -fsSL https://get.docker.com | sh
fi
systemctl enable --now docker >/dev/null
usermod -aG docker "$DEPLOY_USER"

if [ "$(docker info --format '{{.Swarm.LocalNodeState}}')" != "active" ]; then
  ADVERTISE="$(hostname -I | awk '{print $1}')"
  info "Iniciando Swarm (advertise $ADVERTISE)"
  docker swarm init --advertise-addr "$ADVERTISE" >/dev/null
fi

# --- 3. Clon del repo ----------------------------------------------------------------------------
if [ ! -d "$REPO_DIR/.git" ]; then
  info "Clonando $REPO_URL ($BRANCH) en $REPO_DIR"
  as_user "git clone --branch '$BRANCH' '$REPO_URL' '$REPO_DIR'"
fi

# --- 4. .env y token interno ---------------------------------------------------------------------
if [ ! -f "$REPO_DIR/.env" ]; then
  if [ -f "$ENV_SOURCE" ]; then
    info "Instalando el .env de $TARGET_ENV"
    install -m 600 -o "$DEPLOY_USER" -g "$DEPLOY_USER" "$ENV_SOURCE" "$REPO_DIR/.env"
  else
    warn "no hay .env: copiarlo a $REPO_DIR/.env (desde .env.$TARGET_ENV.example) y volver a correr este script."
    exit 0
  fi
fi
as_user "cd '$REPO_DIR' && ./scripts/set-internal-token.sh"

# Valores del .env que se usan abajo (en un subshell, para no mezclar con este script).
env_get() { as_user "set -a; . '$REPO_DIR/.env'; printf '%s' \"\${$1:-}\""; }
DOMAIN="$(env_get DOMAIN)"
NR_KEY_SET="$( [ -n "$(env_get NEW_RELIC_LICENSE_KEY)" ] && echo yes || echo no )"

# --- 5. Login en GHCR ----------------------------------------------------------------------------
if [ -n "${GHCR_USERNAME:-}" ] && [ -n "${GHCR_TOKEN:-}" ]; then
  info "docker login ghcr.io como $GHCR_USERNAME"
  printf '%s' "$GHCR_TOKEN" | runuser -l "$DEPLOY_USER" -c "docker login ghcr.io -u '$GHCR_USERNAME' --password-stdin" >/dev/null
fi

# --- Agente de infraestructura de New Relic ------------------------------------------------------
if [ "$NR_KEY_SET" = yes ] && [ -x "$REPO_DIR/scripts/install-newrelic-infra.sh" ]; then
  info "Instalando el agente de New Relic Infrastructure"
  "$REPO_DIR/scripts/install-newrelic-infra.sh" "$TARGET_ENV" "$REPO_DIR/.env" \
    || warn "fallo la instalacion del agente de New Relic; el stack sigue igual."
else
  warn "se omite el agente de New Relic (sin NEW_RELIC_LICENSE_KEY en el .env o sin el script en $BRANCH)."
fi

# --- DuckDNS -------------------------------------------------------------------------------------
if [ -n "${DUCKDNS_DOMAIN:-}" ] && [ -n "${DUCKDNS_TOKEN:-}" ]; then
  info "Apuntando $DUCKDNS_DOMAIN.duckdns.org a ${PUBLIC_IP:-la IP de salida}"
  resp="$(curl -fsS "https://www.duckdns.org/update?domains=$DUCKDNS_DOMAIN&token=$DUCKDNS_TOKEN&ip=${PUBLIC_IP:-}" || true)"
  [ "$resp" = "OK" ] || warn "DuckDNS respondio '$resp' (revisar dominio y token)."
fi

# --- 6. Certificado HTTPS y primer deploy --------------------------------------------------------
# init-letsencrypt.sh necesita que DOMAIN ya apunte a esta VM.
resolves_here() {
  [ -n "$DOMAIN" ] && [ -n "${PUBLIC_IP:-}" ] || return 1
  [ "$(dig +short "$DOMAIN" @1.1.1.1 | tail -n1)" = "$PUBLIC_IP" ]
}

CERT_OK="$(docker run --rm -v snippet-searcher_certbot_conf:/etc/letsencrypt alpine \
  sh -c "[ -f /etc/letsencrypt/live/$DOMAIN/fullchain.pem ] && echo yes || echo no" 2>/dev/null || echo no)"

if [ "$CERT_OK" = yes ]; then
  info "Ya hay certificado para $DOMAIN"
else
  info "Esperando que $DOMAIN resuelva a $PUBLIC_IP (max 5 min)"
  for _ in $(seq 1 30); do resolves_here && break; sleep 10; done
  if resolves_here; then
    info "Pidiendo el certificado (init-letsencrypt.sh)"
    as_user "cd '$REPO_DIR' && ./scripts/init-letsencrypt.sh"
  else
    warn "$DOMAIN no resuelve a $PUBLIC_IP: apuntarlo en DuckDNS y volver a correr este script."
    exit 0
  fi
fi

info "Deploy del stack (stack-deploy.sh)"
as_user "cd '$REPO_DIR' && ./scripts/stack-deploy.sh"

info "Listo. Ver el estado con: docker stack services snippet-searcher"
