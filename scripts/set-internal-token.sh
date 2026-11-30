#!/usr/bin/env bash
# Genera INTERNAL_API_TOKEN (64 hex, 256 bits) y lo escribe en el .env de la VM.
# Pensado para correrlo a mano en cada VM; no toca Docker, el stack ni git.
#
# Uso:
#   ./scripts/set-internal-token.sh [--rotate] [path-al-.env]
#
# - Sin --rotate no hace nada si el .env ya tiene un INTERNAL_API_TOKEN no vacio.
# - Reemplaza la linea INTERNAL_API_TOKEN=... existente (o la agrega al final) conservando el
#   modo y el owner del archivo. El valor nunca se imprime.
# - Despues hay que redesplegar JUNTOS snippet-service, permission-service, language-service,
#   language-worker y assets-service (un deploy del stack lo hace); ver README.
set -euo pipefail

# ${BASH_SOURCE[0]:-$0}: tambien funciona por stdin (bash -s -- <path-al-.env> < script).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
DEFAULT_ENV_FILE="$SCRIPT_DIR/../.env"
VAR=INTERNAL_API_TOKEN

die() { echo "ERROR: $*" >&2; exit 1; }
info() { echo "==> $*"; }

usage() {
  cat >&2 <<USAGE
Uso: $0 [--rotate] [path-al-.env]

  --rotate      genera un token nuevo aunque ya exista uno
  path-al-.env  por defecto: $DEFAULT_ENV_FILE
USAGE
  exit 2
}

ROTATE=0
POSITIONAL=()
for arg in "$@"; do
  case "$arg" in
    --rotate) ROTATE=1 ;;
    -h|--help) usage ;;
    -*) echo "Opcion desconocida: $arg" >&2; usage ;;
    *) POSITIONAL+=("$arg") ;;
  esac
done
[ "${#POSITIONAL[@]}" -le 1 ] || usage
ENV_FILE="${POSITIONAL[0]:-$DEFAULT_ENV_FILE}"

[ -f "$ENV_FILE" ] || die "No existe el archivo de entorno: $ENV_FILE"
# Si es un symlink se edita el destino (mv sobre el link lo reemplazaria por un archivo).
ENV_FILE="$(readlink -f "$ENV_FILE")"
[ -r "$ENV_FILE" ] && [ -w "$ENV_FILE" ] || die "Sin permiso de lectura/escritura sobre $ENV_FILE (correr como su owner)."

# Lee el valor actual igual que el deploy (el .env es shell), en un subshell y sin imprimirlo.
current_length() {
  (
    unset "$VAR"
    set -a
    # shellcheck disable=SC1090
    . "$1" >/dev/null 2>&1
    printf '%s' "${!VAR:-}" | wc -c
  )
}

CURRENT_LEN="$(current_length "$ENV_FILE" | tr -dc '0-9')"
if [ "${CURRENT_LEN:-0}" -gt 0 ] && [ "$ROTATE" -ne 1 ]; then
  info "$VAR ya esta definido en $ENV_FILE ($CURRENT_LEN caracteres); no se cambia. Usar --rotate para generar otro."
  exit 0
fi

# 32 bytes aleatorios en hex (64 caracteres). openssl si esta; si no, /dev/urandom.
if command -v openssl >/dev/null 2>&1; then
  NEW_TOKEN="$(openssl rand -hex 32)"
else
  NEW_TOKEN="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"
fi
case "$NEW_TOKEN" in
  *[!0-9a-f]*) die "El token generado no es hexadecimal." ;;
esac
[ "${#NEW_TOKEN}" -eq 64 ] || die "El token generado no tiene 64 caracteres."

umask 077
TMP="$(mktemp "${ENV_FILE}.XXXXXX")"
trap 'rm -f "$TMP"' EXIT

# Reemplaza la primera linea VAR=... (o export VAR=...) en su lugar y descarta duplicados; si no
# hay ninguna, la agrega al final. El token llega a awk por entorno, no por argumentos (ps).
NEW_TOKEN="$NEW_TOKEN" awk -v var="$VAR" '
  BEGIN { line = var "=\047" ENVIRON["NEW_TOKEN"] "\047"; done = 0 }
  $0 ~ "^[[:space:]]*(export[[:space:]]+)?" var "=" {
    if (!done) { print line; done = 1 }
    next
  }
  { print }
  END {
    if (!done) {
      print ""
      print "# Autenticacion entre servicios (header X-Internal-Token). Generado por scripts/set-internal-token.sh."
      print line
    }
  }
' "$ENV_FILE" > "$TMP"

# Conserva modo y owner del .env original antes de reemplazarlo de forma atomica.
chmod --reference="$ENV_FILE" "$TMP"
chown --reference="$ENV_FILE" "$TMP" 2>/dev/null \
  || die "No se pudo conservar el owner de $ENV_FILE: correr el script como su owner (o con sudo)."

# Verificacion antes de reemplazar: el .env nuevo carga y tiene exactamente el token generado.
NEW_LEN="$(current_length "$TMP" | tr -dc '0-9')"
[ "${NEW_LEN:-0}" -eq 64 ] || die "Verificacion fallida: el .env generado no carga un $VAR de 64 caracteres."
CHECK="$(
  unset "$VAR"
  set -a
  # shellcheck disable=SC1090
  . "$TMP" >/dev/null 2>&1
  [ "${!VAR:-}" = "$NEW_TOKEN" ] && echo ok
)"
[ "$CHECK" = ok ] || die "Verificacion fallida: el valor cargado no coincide con el generado."

mv -f "$TMP" "$ENV_FILE"
trap - EXIT
unset NEW_TOKEN

if [ "$ROTATE" -eq 1 ] && [ "${CURRENT_LEN:-0}" -gt 0 ]; then
  info "$VAR rotado en $ENV_FILE (64 hex; el valor no se muestra)."
else
  info "$VAR generado en $ENV_FILE (64 hex; el valor no se muestra)."
fi
info "Siguiente paso: redesplegar el stack para que snippet-service, permission-service,"
info "language-service, language-worker y assets-service tomen el mismo valor a la vez"
info "(Actions > Deploy > Run workflow, o ./scripts/stack-deploy.sh en la VM)."
