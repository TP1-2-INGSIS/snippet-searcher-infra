#!/usr/bin/env bash
# Despliega el stack snippet-searcher en la VM sin cambiar la imagen de los servicios de aplicacion.
# Lo corre .github/workflows/deploy.yml despues de actualizar el repo; sirve igual para un deploy
# manual (en vez de `docker stack deploy` a mano).
#
# Uso (en la VM):
#   ./scripts/stack-deploy.sh [--dry-run] [path-al-.env]
#
# Por que: docker-stack.yml usa ${X_IMAGE:-ghcr.io/...:latest}. Sin la variable, cada deploy de
# infra volvia todos los servicios al tag flotante y pisaba el <sha7>/dev-<sha7> que dejo el CD de
# cada servicio (o un rollback). Regla, por servicio de aplicacion:
#   1. si el .env define <X>_IMAGE, se usa ese valor (pin explicito; aviso si es :latest o :dev);
#   2. si no, se exporta la imagen que corre hoy (Spec de `docker service inspect`, con digest);
#   3. si el servicio no existe (primer deploy), queda el default del stack.
# --dry-run muestra las imagenes resueltas y no despliega.
set -euo pipefail

STACK=snippet-searcher
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

DRY_RUN=0
ENV_FILE="$REPO_DIR/.env"
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    -h|--help) echo "Uso: $0 [--dry-run] [path-al-.env]" >&2; exit 2 ;;
    -*) echo "Opcion desconocida: $arg" >&2; exit 2 ;;
    *) ENV_FILE="$arg" ;;
  esac
done

[ -f "$ENV_FILE" ] || { echo "ERROR: no existe el archivo de entorno: $ENV_FILE" >&2; exit 1; }
cd "$REPO_DIR"

# El .env vive solo en la VM; valores entre comillas simples (ver README).
set -a
# shellcheck disable=SC1090
. "$ENV_FILE"
set +a

# Compatibilidad: antes una sola variable fijaba language-service y language-worker.
if [ -z "${LANGUAGE_WORKER_IMAGE:-}" ] && [ -n "${LANGUAGE_SERVICE_IMAGE:-}" ]; then
  export LANGUAGE_WORKER_IMAGE="$LANGUAGE_SERVICE_IMAGE"
fi

# keep_running_image <VARIABLE> <servicio-del-stack>
keep_running_image() {
  local var="$1" svc="${STACK}_$2" ref name tag current
  ref="${!var:-}"
  if [ -n "$ref" ]; then
    name="${ref##*/}"
    case "$name" in
      *@sha256:*) tag="" ;;
      *:*) tag="${name##*:}" ;;
      *) tag="latest" ;;
    esac
    echo "$var: fijada por el .env -> $ref"
    if [ "$tag" = "latest" ] || [ "$tag" = "dev" ]; then
      echo "::warning title=Imagen flotante en el .env::$var=$ref usa un tag flotante: cada deploy de infra puede cambiar $svc. Comentar la linea en el .env o fijar un tag inmutable."
    fi
    return 0
  fi
  if ! printf '%s\n' "$EXISTING" | grep -qxF "$svc"; then
    echo "$var: $svc no existe todavia; se usa el default del stack"
    return 0
  fi
  # Si el servicio existe, leer su imagen tiene que funcionar: ante un error se aborta el deploy
  # (caer al default revertiria el servicio a :latest).
  current="$(docker service inspect --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}' "$svc")"
  [ -n "$current" ] || { echo "ERROR: no se pudo leer la imagen de $svc" >&2; exit 1; }
  export "$var=$current"
  echo "$var: se conserva la imagen en ejecucion de $svc -> $current"
}

# Servicios existentes (falla si no hay acceso a Docker/Swarm, antes de tocar nada).
EXISTING="$(docker service ls --format '{{.Name}}')"

keep_running_image UI_IMAGE ui
keep_running_image SNIPPET_SERVICE_IMAGE snippet-service
keep_running_image LANGUAGE_SERVICE_IMAGE language-service
keep_running_image LANGUAGE_WORKER_IMAGE language-worker
keep_running_image PERMISSION_SERVICE_IMAGE permission-service
keep_running_image ASSETS_SERVICE_IMAGE assets-service

if [ "$DRY_RUN" -eq 1 ]; then
  echo "--dry-run: no se despliega."
  exit 0
fi

docker stack deploy -c docker-stack.yml --with-registry-auth "$STACK"
