# Runbook: rollback de un servicio

Cómo volver un servicio de aplicación (`ui`, `snippet-service`, `permission-service`, `language-service`, `language-worker`, `assets-service`) a una imagen anterior en dev o prod. Infra (nginx, Redis, Postgres) no entra acá: se revierte con un commit en este repo.

## 1. Cuándo hacer rollback

Rollback si, después de un deploy de ese servicio:

- el servicio no levanta o reinicia en loop (`docker service ps` con tareas `Failed`/`Rejected`);
- sube la tasa de 5xx o la latencia p99 (alertas de New Relic, `monitoring-config`), o falla el monitor de Synthetics;
- se rompe un flujo de usuario (login, crear/ejecutar snippets) y el fix no es inmediato.

Preferir **fix forward** (un commit nuevo) si el arreglo es trivial y el CD lo despliega en minutos, o si el deploy incluyó una migración que la versión vieja no tolera (sección 6).

## 2. Automático vs manual

- **Automático (Swarm):** cada servicio con healthcheck tiene `update_config.failure_action: rollback`. Si la tarea nueva no queda *healthy* (o se cae dentro de la ventana `monitor`), Swarm vuelve solo a la Spec anterior y el CD del servicio falla con `rollback_completed`. Solo cubre fallas de arranque/health, **no** bugs funcionales: esos requieren rollback manual.
- language-worker tiene su propio healthcheck y `update_config`, pero Swarm lo revierte por separado de language-service: si el CD de Language falla en uno, revisar que los dos quedaron en la misma imagen (`rollback.sh language <tag>`).
- **Manual (preferido): GitHub Actions** > *Rollback* > *Run workflow*: ambiente, servicio y tag opcional. Queda registrado quién, qué y cuándo. Comparte el grupo de concurrencia con *Deploy*.
- **Manual en la VM:** `./scripts/rollback.sh <servicio> [<tag>]` desde `~/snippet-searcher-infra` (mismo script que usa el workflow).

Servicios: `snippet-service`, `permission-service`, `assets-service`, `ui`, `language-service`, `language-worker` o `language` (los dos de Language, que comparten imagen; es lo que despliega el CD de Language).

- **Sin tag:** `docker service rollback` vuelve a la Spec anterior. El script se niega si la Spec anterior tiene la misma imagen (el último cambio fue de configuración, p. ej. un deploy de infra: revertirlo desharía variables de entorno). Ojo: un segundo rollback sin tag vuelve a la versión nueva (Swarm intercambia Spec y PreviousSpec).
- **Con tag:** hace `docker pull` (valida que el tag exista) y `docker service update --with-registry-auth --image ghcr.io/tp1-2-ingsis/<imagen>:<tag>`. Es lo más explícito; usarlo siempre que se sepa el tag.

Un deploy de infra **no** deshace un rollback: `scripts/stack-deploy.sh` conserva la imagen que corre. Sí lo pisa el próximo push del repo del servicio (su CD despliega el commit nuevo): revertir o arreglar el commit malo en `dev`/`main` de ese repo.

## 3. Cómo encontrar el tag anterior

Tags: dev usa `dev-<sha7>`, prod `<sha7>` (mismo commit que en dev, re-tageado) y los releases `X.Y.Z`.

```sh
# En la VM: imagen actual y la de la Spec anterior
docker service inspect snippet-searcher_snippet-service \
  --format 'actual: {{.Spec.TaskTemplate.ContainerSpec.Image}}{{"\n"}}anterior: {{if .PreviousSpec}}{{.PreviousSpec.TaskTemplate.ContainerSpec.Image}}{{end}}'
# Tags ya bajados en la VM (los anteriores suelen estar)
docker image ls ghcr.io/tp1-2-ingsis/snippet-service
```

Fuera de la VM: `git log --oneline origin/dev` (o `origin/main`) en el repo del servicio da los `<sha7>`; las corridas del CD del servicio en Actions muestran el tag desplegado; la página del paquete en GHCR (org > Packages) lista los tags; los GitHub Releases listan las versiones `X.Y.Z`.

## 4. Procedimiento

1. Avisar al equipo y frenar merges al repo del servicio afectado.
2. Elegir el tag (sección 3) y revisar si en el medio hay migraciones (sección 6).
3. Actions > *Rollback* > ambiente, servicio, tag > *Run workflow* (o `./scripts/rollback.sh` en la VM).
4. El job falla si el servicio no queda en `completed` (con tag) o `rollback_completed` (sin tag).
5. Verificar (sección 5) y abrir un issue con la causa y el commit a revertir.

## 5. Verificación

```sh
docker service ps snippet-searcher_<servicio> --no-trunc | head -5     # tarea nueva Running, imagen esperada
docker service inspect snippet-searcher_<servicio> --format '{{.Spec.TaskTemplate.ContainerSpec.Image}} {{if .UpdateStatus}}{{.UpdateStatus.State}}{{end}}'
docker service logs snippet-searcher_<servicio> --since 5m | tail -50
curl -s -o /dev/null -w '%{http_code}\n' https://<dominio>/            # 200 (UI)
curl -s -o /dev/null -w '%{http_code}\n' https://<dominio>/api/languages  # 401 sin token
curl -s https://<dominio>/api/actuator/health                          # {"status":"UP"} (imagenes con actuator)
```

En New Relic: la tasa de errores y la latencia del servicio vuelven a la línea de base y el monitor de Synthetics pasa. Probar a mano el flujo que se había roto.

## 6. Migraciones de base de datos (Flyway en Snippets)

Las migraciones de Snippets (`src/main/resources/db/migration`, Flyway) son **solo hacia adelante**: un rollback de imagen no deshace el esquema. La versión vieja arranca igual (Flyway ignora por defecto las migraciones "futuras" ya aplicadas y Hibernate `validate` solo chequea las columnas que conoce), pero corre contra el esquema nuevo:

- **Aditivas** (tabla o columna nueva nullable o con default, índices): rollback seguro.
- **Que cambian contratos** (columna que pasa a nullable y empieza a quedar en NULL, renombres, `DROP`, `NOT NULL` sin default): la versión vieja puede fallar. Ejemplo real: `V8__snippet_content_nullable.sql` deja `content` en NULL cuando el contenido vive en Assets; una versión anterior a V8 no sabría leer esos snippets.

Antes de volver a un tag anterior a una migración: leer las migraciones del rango (`git diff <tag-viejo>..<tag-actual> -- src/main/resources/db/migration` en Snippets). Si no son compatibles, hacer fix forward o una migración nueva que compense; no editar ni borrar migraciones aplicadas ni tocar `flyway_schema_history` a mano. Permissions y Assets usan `ddl-auto=update` (Hibernate solo agrega tablas/columnas): volver atrás suele ser compatible, salvo columnas nuevas `NOT NULL` sin default.

`snippet-service` usa `order: start-first`: en cada deploy o rollback la versión vieja y la nueva conviven unos segundos contra la misma base, así que una migración tiene que ser compatible con la versión anterior por el mismo motivo.
