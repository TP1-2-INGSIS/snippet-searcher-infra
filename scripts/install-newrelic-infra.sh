#!/usr/bin/env bash
# Instala (o desinstala) el agente de infraestructura de New Relic en una VM Ubuntu.
# Pensado para correrlo a mano en cada VM; no toca Docker, el stack, el .env ni git.
#
# Uso:
#   sudo ./scripts/install-newrelic-infra.sh <dev|prod> [path-al-.env] [--force]
#   sudo ./scripts/install-newrelic-infra.sh --uninstall
#
# El .env se carga como shell (valores entre comillas simples), igual que el deploy.
# Se toma NEW_RELIC_LICENSE_KEY; la clave nunca se imprime ni se loguea.
set -euo pipefail

MIN_MEM_MB=300
MAX_DISK_PCT=90
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_ENV_FILE="$SCRIPT_DIR/../.env"
CONFIG_FILE=/etc/newrelic-infra.yml
KEY_FILE=/etc/apt/trusted.gpg.d/newrelic-infra.gpg
LIST_FILE=/etc/apt/sources.list.d/newrelic-infra.list
KEY_URL=https://download.newrelic.com/infrastructure_agent/gpg/newrelic-infra.gpg
REPO_URL=https://download.newrelic.com/infrastructure_agent/linux/apt
# Codenames publicados en el repo apt de New Relic (docs de instalacion Linux).
SUPPORTED_CODENAMES="bionic focal groovy hirsute jammy noble"

die() { echo "ERROR: $*" >&2; exit 1; }
info() { echo "==> $*"; }

usage() {
  cat >&2 <<USAGE
Uso:
  sudo $0 <dev|prod> [path-al-.env] [--force]
  sudo $0 --uninstall

  <dev|prod>   ambiente de esta VM (display_name: snippet-searcher-<env>)
  path-al-.env por defecto: $DEFAULT_ENV_FILE
  --force      omite los chequeos de memoria y disco
  --uninstall  detiene el servicio, quita el paquete, el repo apt y $CONFIG_FILE
USAGE
  exit 2
}

FORCE=0
UNINSTALL=0
POSITIONAL=()
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    --uninstall) UNINSTALL=1 ;;
    -h|--help) usage ;;
    -*) echo "Opcion desconocida: $arg" >&2; usage ;;
    *) POSITIONAL+=("$arg") ;;
  esac
done

[ "$(id -u)" -eq 0 ] || die "Debe ejecutarse como root (usar sudo)."

if [ "$UNINSTALL" -eq 1 ]; then
  info "Desinstalando el agente de infraestructura de New Relic"
  if systemctl list-unit-files newrelic-infra.service >/dev/null 2>&1; then
    systemctl disable --now newrelic-infra 2>/dev/null || true
  fi
  DEBIAN_FRONTEND=noninteractive apt-get remove --purge -y newrelic-infra || true
  rm -f "$CONFIG_FILE" "$LIST_FILE" "$KEY_FILE"
  info "Listo: servicio detenido, paquete, repo apt y $CONFIG_FILE eliminados."
  exit 0
fi

[ "${#POSITIONAL[@]}" -ge 1 ] && [ "${#POSITIONAL[@]}" -le 2 ] || usage
ENVIRONMENT="${POSITIONAL[0]}"
ENV_FILE="${POSITIONAL[1]:-$DEFAULT_ENV_FILE}"
case "$ENVIRONMENT" in
  dev|prod) ;;
  *) die "Ambiente invalido '$ENVIRONMENT' (debe ser dev o prod)." ;;
esac

# --- Pre-flight -------------------------------------------------------------
info "Memoria (free -m)"
free -m
info "Disco (df -h /)"
df -h /

AVAIL_MB="$(free -m | awk '/^Mem:/ {print $7}')"
DISK_PCT="$(df --output=pcent / | tail -n1 | tr -dc '0-9')"
if [ "$FORCE" -ne 1 ]; then
  [ "${AVAIL_MB:-0}" -ge "$MIN_MEM_MB" ] \
    || die "Memoria disponible ${AVAIL_MB:-?} MB < ${MIN_MEM_MB} MB. Liberar memoria o usar --force."
  [ "${DISK_PCT:-100}" -le "$MAX_DISK_PCT" ] \
    || die "El disco / esta al ${DISK_PCT}% (> ${MAX_DISK_PCT}%). Liberar espacio o usar --force."
else
  info "--force: se omiten los chequeos de memoria y disco"
fi

# --- Licencia desde el .env (nunca se imprime) --------------------------------
[ -f "$ENV_FILE" ] || die "No existe el archivo de entorno: $ENV_FILE"
set -a
# shellcheck disable=SC1090
. "$ENV_FILE"
set +a
LICENSE_KEY="${NEW_RELIC_LICENSE_KEY:-}"
unset NEW_RELIC_LICENSE_KEY
[ -n "$LICENSE_KEY" ] || die "NEW_RELIC_LICENSE_KEY esta vacia o falta en $ENV_FILE."
case "$LICENSE_KEY" in
  *[!A-Za-z0-9_-]*) die "NEW_RELIC_LICENSE_KEY tiene caracteres inesperados (revisar el .env)." ;;
esac

# --- Repo apt oficial -----------------------------------------------------------
[ -r /etc/os-release ] || die "No se pudo leer /etc/os-release."
# shellcheck disable=SC1091
CODENAME="$(. /etc/os-release; echo "${VERSION_CODENAME:-}")"
[ -n "$CODENAME" ] || die "No se pudo determinar el codename de Ubuntu."
case " $SUPPORTED_CODENAMES " in
  *" $CODENAME "*) ;;
  *) die "Codename '$CODENAME' no soportado por el repo de New Relic (soportados: $SUPPORTED_CODENAMES)." ;;
esac

info "Configurando el repo apt de New Relic para '$CODENAME'"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq curl gnupg ca-certificates
curl -fsSL "$KEY_URL" | gpg --batch --yes --dearmor -o "$KEY_FILE"
chmod 644 "$KEY_FILE"
echo "deb $REPO_URL/ $CODENAME main" > "$LIST_FILE"
apt-get update -qq

info "Instalando newrelic-infra"
apt-get install -y newrelic-infra

# --- Configuracion (modo 600, sin exponer la clave) -----------------------------
# El agente en modo root detecta Docker solo (ContainerSample) si el socket es
# accesible; no se deshabilita nada ni se toca Docker.
info "Escribiendo $CONFIG_FILE (modo 600)"
umask 077
TMP_CFG="$(mktemp "${CONFIG_FILE}.XXXXXX")"
trap 'rm -f "$TMP_CFG"' EXIT
{
  printf 'license_key: "%s"\n' "$LICENSE_KEY"
  printf 'display_name: snippet-searcher-%s\n' "$ENVIRONMENT"
  printf 'custom_attributes:\n'
  printf '  environment: %s\n' "$ENVIRONMENT"
  printf '  project: snippet-searcher\n'
} > "$TMP_CFG"
chown root:root "$TMP_CFG"
chmod 600 "$TMP_CFG"
mv -f "$TMP_CFG" "$CONFIG_FILE"
trap - EXIT
unset LICENSE_KEY

# --- Servicio -----------------------------------------------------------------
info "Habilitando y reiniciando newrelic-infra"
systemctl enable newrelic-infra
systemctl restart newrelic-infra
sleep 5

info "systemctl is-active newrelic-infra"
systemctl is-active newrelic-infra || true
info "Ultimas 20 lineas de journalctl -u newrelic-infra"
journalctl -u newrelic-infra --no-pager -n 20 || true

info "Listo: display_name=snippet-searcher-$ENVIRONMENT, environment=$ENVIRONMENT, project=snippet-searcher"
