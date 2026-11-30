#!/usr/bin/env bash
# Rollback de un servicio de aplicacion del stack snippet-searcher. Corre en la VM (manager del
# Swarm, un solo nodo); lo usa .github/workflows/rollback.yml por SSH. Runbook: docs/rollback.md.
#
# Uso:
#   ./scripts/rollback.sh <servicio> [<tag>]
#
#   <servicio>  ui | snippet-service | permission-service | assets-service | language-service |
#               language-worker | language (language-service + language-worker, misma imagen)
#               (alias: snippets, permissions, assets, worker)
#   <tag>       sin tag: `docker service rollback` (vuelve a la Spec anterior del servicio).
#               con tag: `docker service update --with-registry-auth --image ghcr.io/tp1-2-ingsis/<imagen>:<tag>`
#               (dev-<sha7> en dev, <sha7> o X.Y.Z en prod).
#
# Todo va dentro de main(): bash lee el script completo antes de ejecutar (se puede pasar por
# stdin con `ssh ... bash -s -- <servicio> [<tag>] < scripts/rollback.sh`).
set -euo pipefail

main() {
  local STACK=snippet-searcher REGISTRY=ghcr.io/tp1-2-ingsis
  local name="${1:-}" tag="${2:-}" image_name svc full
  local -a services=()

  if [ -z "$name" ] || [ "$#" -gt 2 ] || [ "$name" = "-h" ] || [ "$name" = "--help" ]; then
    sed -n '2,15p' "${BASH_SOURCE[0]:-/dev/null}" 2>/dev/null | sed 's/^# \{0,1\}//' >&2 || true
    echo "Uso: rollback.sh <servicio> [<tag>]" >&2
    exit 2
  fi

  case "$name" in
    ui|printscript-ui) services=(ui); image_name=printscript-ui ;;
    snippet-service|snippets|snippet) services=(snippet-service); image_name=snippet-service ;;
    permission-service|permissions|permission) services=(permission-service); image_name=permission-service ;;
    assets-service|assets) services=(assets-service); image_name=assets ;;
    language) services=(language-service language-worker); image_name=language-service ;;
    language-service) services=(language-service); image_name=language-service ;;
    language-worker|worker) services=(language-worker); image_name=language-service ;;
    *) echo "ERROR: servicio desconocido '$name'." >&2; exit 2 ;;
  esac

  if [ -n "$tag" ] && ! [[ "$tag" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]]; then
    echo "ERROR: tag invalido '$tag'." >&2
    exit 2
  fi

  # Validar todo antes de tocar nada (en `language`, ambos servicios).
  for svc in "${services[@]}"; do
    full="${STACK}_$svc"
    docker service inspect "$full" >/dev/null 2>&1 || { echo "ERROR: no existe el servicio $full." >&2; exit 1; }
    if [ -z "$tag" ]; then
      local cur prev
      cur="$(docker service inspect --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}' "$full")"
      prev="$(docker service inspect --format '{{if .PreviousSpec}}{{.PreviousSpec.TaskTemplate.ContainerSpec.Image}}{{end}}' "$full")"
      if [ -z "$prev" ]; then
        echo "ERROR: $full no tiene Spec anterior; indicar un tag." >&2
        exit 1
      fi
      if [ "$prev" = "$cur" ]; then
        # El ultimo cambio fue de configuracion (p. ej. un deploy de infra), no de imagen:
        # `docker service rollback` revertiria esa configuracion y dejaria la misma imagen.
        echo "ERROR: la Spec anterior de $full tiene la misma imagen ($cur). Indicar el tag al que volver." >&2
        exit 1
      fi
      echo "$full: $cur -> $prev (Spec anterior)"
    fi
  done

  local image="" state rc=0
  if [ -n "$tag" ]; then
    image="$REGISTRY/$image_name:$tag"
    # Swarm de un nodo: el pull valida que el tag exista y deja la imagen lista en la VM.
    echo "==> docker pull $image"
    docker pull -q "$image" >/dev/null || { echo "ERROR: no se pudo bajar $image (el tag existe?)." >&2; exit 1; }
  fi

  for svc in "${services[@]}"; do
    full="${STACK}_$svc"
    echo "==> $full: antes $(docker service inspect --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}' "$full")"
    if [ -n "$tag" ]; then
      docker service update --with-registry-auth --detach=false --image "$image" "$full" || rc=$?
    else
      docker service rollback --detach=false "$full" || rc=$?
    fi
    state="$(docker service inspect --format '{{if .UpdateStatus}}{{.UpdateStatus.State}}{{end}}' "$full")"
    echo "==> $full: estado '${state:-sin update}', ahora $(docker service inspect --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}' "$full")"
    docker service ps "$full" --filter desired-state=running --format '    {{.Name}} {{.Image}} {{.CurrentState}}'

    local ok=0
    if [ -n "$tag" ]; then
      case "$state" in completed|"") ok=1 ;; esac
    else
      [ "$state" = "rollback_completed" ] && ok=1
    fi
    if [ "$ok" -ne 1 ] || [ "$rc" -ne 0 ]; then
      echo "ERROR: $full termino en estado '${state:-?}' (exit $rc). Si es rollback_completed tras un update con tag, Swarm revirtio la imagen nueva por fallar su healthcheck." >&2
      exit 1
    fi
  done
  echo "Rollback OK: ${services[*]}${tag:+ -> $image}"
}

main "$@"
