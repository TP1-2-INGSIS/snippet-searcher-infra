# Decisiones de diseño (ADR)

Resumen de las decisiones transversales de la plataforma. Las decisiones internas de Snippets (formato de error, 404 vs 403, etc.) están en el `docs/design-decisions.md` de ese repo. Todas las decisiones de esta página están tomadas.

## Decisiones transversales

### T1 · El JWT se valida solo en Snippets
- **Contexto:** nginx solo expone `/api/`, que va a Snippets. Los demás servicios no son alcanzables desde afuera.
- **Opciones:** validar en cada servicio, o validar en Snippets y confiar en la red interna.
- **Decisión:** Snippets valida el JWT de Auth0 (firma, issuer y audience). Permissions, Language y Assets quedan internos.
- **Consecuencias:** una sola configuración de seguridad. La red del stack es parte del modelo de confianza.

### T2 · `X-User-Id` solo con un flag
- **Contexto:** los tests, el entorno local y el e2e no tienen Auth0.
- **Decisión:** el header `X-User-Id` (y `?userId=` en el WebSocket) solo se acepta con `AUTH_HEADER_IDENTITY_ENABLED=true`. Por defecto es `false` y nunca se activa en prod.
- **Consecuencias:** los tests siguen siendo simples y prod no acepta identidades sin firma.

### T3 · Usuarios en Auth0, no en Permissions
- **Contexto:** Permissions tenía registro y login propios con BCrypt.
- **Decisión (ya en `main`):** `GET /users?search=&limit=` de Permissions busca en la Management API de Auth0 (`GET /api/v2/users`). Se eliminaron `/auth/register`, `/auth/login`, la entidad `User` y BCrypt. Los permisos guardan `user_id` como string sin FK, así que el `sub` de Auth0 sirve tal cual. Se elige con `USERS_PROVIDER`: `auth0` busca en Auth0; `none` (el default) devuelve una lista vacía y avisa al arrancar. Con `auth0` hacen falta `AUTH0_DOMAIN`, `AUTH0_MGMT_CLIENT_ID` y `AUTH0_MGMT_CLIENT_SECRET`, y el servicio no arranca si falta alguna. Si Auth0 falla, responde 502 `USERS_PROVIDER_ERROR`.
- **Consecuencias:** hace falta una app Machine to Machine con scope `read:users` y sus credenciales en el `.env` de la VM.

### T4 · El formateo asíncrono pisa el contenido original
- **Contexto:** antes el formateo asíncrono por cambio de reglas guardaba el formateado aparte (segundo blob en Assets con id derivado `nameUUIDFromBytes("formatted:" + id)` y `formatted_source_hash` en `snippets-db`) y el original nunca se pisaba. Eso obligaba a mantener dos copias y una guardia de hash.
- **Decisión (del responsable del proyecto, 2026-12-01):** el código no vive en Postgres: hay una sola copia, el blob en Assets bajo el `snippetId`. El formateo asíncrono **pisa** ese contenido original. Si el formateado es igual al actual no se escribe nada. Tras pisar, Snippets re-encola un `LINT` del snippet, porque el formateo mueve posiciones. El editor muestra el formateado: `SnippetDetail` expone `formatStatus` (`PENDING`/`DONE`/`FAILED`) y la UI re-consulta mientras está `PENDING` y actualiza el editor si no hay cambios sin guardar. La descarga "formateada" formatea al vuelo con las reglas `FORMAT` del owner. Una migración Flyway nueva dropea `formatted_source_hash` y `formatted_content`; los blobs formateados legados se borran recién al borrar cada snippet.
- **Consecuencias:** una sola copia y sin guardia de hash. Tras un formateo automático el original y el formateado coinciden, así que la nota de US13 ("descargar original y formateada") se acepta con esa limitación. **Alternativa descartada:** conservar ambas versiones (original intacto más formateado aparte), que cumplía US13 al pie de la letra; el responsable del proyecto eligió pisar el original.

### T5 · El estado de las tareas vive en la base de Snippets
- **Contexto:** Redis es un transporte y puede perder o duplicar mensajes.
- **Decisión:** una fila de estado por snippet (el patrón de la clase de procesamiento asíncrono): responde 202, procesa aparte y re-encola las tareas colgadas. El `contentHash` evita aplicar un resultado viejo.
- **Consecuencias:** la UI consulta el listado y ve `pending`. Redis se puede vaciar sin perder información.

### T6 · Los eventos llevan el contenido
- **Decisión:** los eventos de Redis incluyen el contenido del snippet (son chicos), así que el worker no necesita leer de Assets.
- **Consecuencias:** los workers no dependen de Assets. Los mensajes son más grandes.

### T7 · Revalidación por `engineVersion`
- **Decisión:** Language informa la versión de su motor (la del artefacto CNC) en `GET /languages`. `EngineVersionWatcher` de Snippets la compara con la última guardada (tabla `language_engine_version`) al arrancar y cada `ENGINE_CHECK_INTERVAL` (10 minutos por defecto). Si cambió, o el lenguaje es nuevo, encola solo `LINT` por snippet, con las reglas de su owner; un código inválido termina en `FAILED`. `POST /snippets/revalidate` hace lo mismo a pedido para los snippets del usuario.
- **Consecuencias:** cumple "con cada versión nueva del parser se re-evalúan todos los snippets", sin depender de un aviso externo.

### T8 · Auto-tests asíncronos al editar (US16)
- **Contexto:** la primera versión corría los tests de forma sincrónica dentro del PUT, que quedaba atado a la duración de Language y a sus fallas.
- **Opciones:** (A) sincrónico en el PUT; (B) asíncrono después del commit; (C) mandarlos a Redis Streams.
- **Decisión:** B. Al actualizar el contenido, todos los tests pasan a `PENDING` en la misma transacción y un ejecutor asíncrono (tras el commit) los corre uno a uno contra Language y actualiza `lastStatus` (`NOT_RUN`, `PENDING`, `PASSED`, `FAILED`). Un test que falla por infraestructura queda `FAILED` y el resto sigue. El resultado no modifica el update.
- **Consecuencias:** el PUT responde rápido y la UI hace polling de `GET /snippets/{id}/tests`. No hace falta Redis para esto (son pocos tests por snippet); si el proceso se cae a mitad, los tests quedan `PENDING` hasta la próxima edición o corrida manual.

### T9 · Tests en streaming reusando el WebSocket interactivo de Language (US9)
- **Contexto:** la corrida de tests por REST devolvía todo junto al final y duplicaba la lógica de ejecución que ya tenía `/languages/{lang}/run`.
- **Opciones:** (A) seguir con `POST .../run` y `/languages/{lang}/test`; (B) WebSocket `/snippets/{id}/tests/{testId}/run` en Snippets que reusa el WebSocket de ejecución de Language.
- **Decisión:** B. Snippets contesta cada `input-request` con el siguiente input del test, reenvía los `output` en vivo y termina con un `result` (`PASSED` o `FAILED`, con `expectedOutputs`, `actualOutputs` y `error`). Sin inputs suficientes el test es `FAILED`; los errores de infraestructura salen como `{type: error}`. El REST sigue existiendo.
- **Consecuencias:** una sola ruta de ejecución en Language y feedback inmediato en la UI. nginx no cambia: `/api/` ya reenvía `Upgrade`. El token va en `?access_token=` (ya excluido del access log).

## Decisiones D1 a D5

### D1 · Procesamiento asíncrono con workers de Language
- **Contexto:** lint y formato masivos (US12, US15) y la revalidación pueden ser largos y deben tolerar fallas.
- **Opciones:** (A) Snippets publica en `tasks:printscript` y workers de Language procesan y publican en `tasks:results`; (B) Snippets encola y consume él mismo, llamando a Language por REST.
- **Decisión:** A. Los workers son la misma imagen de Language con `APP_MODE=worker` y N réplicas.
- **Consecuencias:** más piezas (Redis y workers) pero se reusa el worker existente, se escala por réplicas y un snippet que falla tres veces queda en `FAILED` sin frenar al resto.

### D2 · Ejecución interactiva por WebSocket
- **Contexto:** la US10 pide dar inputs a medida que se piden y ver los outputs a medida que se imprimen.
- **Opciones:** (A) WebSocket UI, Snippets y Language; (B) HTTP "replay", re-ejecutando con los inputs acumulados.
- **Decisión:** A. Snippets valida token y permiso y hace de relay. nginx ya tenía los headers de `Upgrade`.
- **Consecuencias:** es streaming real, a costa de manejar sesiones, timeouts (60 s por input, 5 min en total) y códigos de cierre. B queda como plan de contingencia.

### D3 · Assets con Azure Blob Storage
- **Contexto:** el diseño original tenía un servicio de assets para el contenido, que nadie llamaba.
- **Opciones:** (A) integrarlo con Azure Blob en prod y Azurite en dev y e2e; (A') Azurite también en prod; (B) no usarlo y guardar el contenido en Postgres.
- **Decisión:** A. Snippets guarda la metadata y Assets el contenido.
- **Consecuencias:** una dependencia más y una storage account en Azure. Dev y e2e funcionan sin credenciales reales.

### D4 · Branching dev y main
- **Contexto:** la consigna de infraestructura pide ambientes separados.
- **Opciones:** (A) seguir con `main` al principio y pasar a `dev` al tener el ambiente, con un release `dev` a `main` por ola; (B) todo a `dev` desde el inicio.
- **Decisión:** A.
- **Consecuencias:** `dev` despliega a la VM dev y `main` a la de prod. Los tags de imagen distinguen el ambiente (`:dev`, `:latest`).

### D5 · Dos VMs, una por ambiente
- **Contexto:** hay que tener dev y prod, cada uno con la base, Redis, los workers y los servicios.
- **Opciones:** (A) una VM por ambiente; (B) una VM con dos stacks.
- **Decisión:** A.
- **Consecuencias:** cuesta más pero aísla los ambientes y evita quedarse sin RAM con dos copias de todo. Cada VM es su propio Swarm con el stack `snippet-searcher` y su subdominio DuckDNS.

## Endurecimiento (H1 a H6)

### H1 · Headers de seguridad y CSP en nginx, con la CSP en report-only primero
- **Contexto:** el servidor HTTPS no mandaba ningún header de seguridad y anunciaba la versión de nginx.
- **Decisión:** en el servidor HTTPS: `Strict-Transport-Security: max-age=31536000; includeSubDomains` (sin `preload`), CSP, `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY` + `frame-ancestors 'none'`, `Referrer-Policy: strict-origin-when-cross-origin`, `Permissions-Policy` que apaga cámara, micrófono, geolocalización, pagos, USB y sensores, y `server_tokens off` (también en la config HTTP). Viven en `nginx/conf.d/security-headers.conf.template`, que se incluye en el server y en **cada** location: nginx no hereda `add_header` si la location define el suyo (`/api/` agrega `X-Request-ID`). Todos con `always` (4xx, 5xx y páginas de error). nginx oculta esos mismos headers del upstream (`proxy_hide_header`) para no duplicar los que pone Spring Security.
- **HSTS:** un año es lo que recomienda OWASP y alcanza para SSL Labs A+; HTTPS ya es obligatorio (redirect 301) y certbot renueva solo. `includeSubDomains` solo cubre `*.<dominio>`: dev y prod son hermanos bajo `duckdns.org` (que está en la Public Suffix List), así que uno no afecta al otro. Sin `preload`: no se puede preloadear un subdominio de un sufijo compartido y salir de la lista tarda meses. El desafío ACME va por HTTP al puerto 80 y Let's Encrypt no aplica HSTS. Costo: un navegador que ya vio el header no deja entrar por HTTP durante un año (p. ej. a una VM recién creada que todavía sirve HTTP sin certificado).
- **CSP:** `default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' https://s.gravatar.com https://i0.wp.com https://i1.wp.com https://i2.wp.com https://cdn.auth0.com https://*.googleusercontent.com https://avatars.githubusercontent.com; font-src 'self'; connect-src 'self' wss://<DOMAIN> https://<AUTH0_DOMAIN>; frame-src https://<AUTH0_DOMAIN>; object-src 'none'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'; upgrade-insecure-requests`. Sale de la fuente y del build de printscript-ui: `dist/index.html` tiene un solo script de módulo y una hoja de estilos, sin inline, sin fuentes web ni `data:`; emotion (MUI) inyecta `<style>`, de ahí `'unsafe-inline'` solo en estilos (los nonces exigirían reescribir el HTML en cada request); Auth0 SPA pide el token con `fetch` a `/oauth/token` y renueva la sesión con un iframe oculto a `/authorize?prompt=none` (`connect-src` y `frame-src`); `/authorize` y `/v2/logout` son navegaciones, que la CSP no restringe; los avatares son el `picture` de Auth0 (`s.gravatar.com`, que para usuarios sin Gravatar redirige al avatar por defecto de `cdn.auth0.com` a través de su proxy `i0`–`i2.wp.com`, o Google y GitHub según las conexiones del tenant; un host que falte solo deja el avatar en blanco); los WebSocket de ejecución y de tests van por `/api` al mismo origen, con `wss://<DOMAIN>` explícito porque Safari viejo no lo cubre con `'self'`. `AUTH0_DOMAIN` (el del `.env`, sin `https://`) llega al proxy y se valida como hostname antes de renderizarlo. `upgrade-insecure-requests` se ignora en report-only (el navegador lo avisa en la consola).
- **Report-only primero (`CSP_MODE`):** la CSP se dedujo leyendo el código, no se probó en un navegador contra el tenant real. Un error en modo enforce rompe el login para todos; en report-only solo aparece en la consola del navegador. Default `report-only`; se pasa a `CSP_MODE='enforce'` en el `.env` de dev, se verifica y después en prod. El resto de los headers va enforced desde el primer día (no pueden romper la SPA) y `X-Frame-Options` protege del clickjacking mientras la CSP sea report-only. Si `AUTH0_DOMAIN` falta o es inválido, el proxy fuerza report-only en vez de bloquear el login. Violación esperada y benigna: zod 4 prueba `new Function("")` una vez para decidir si compila validadores; sin `'unsafe-eval'` sigue sin `eval` (no se agrega `'unsafe-eval'`). **Verificado en dev el 30/11** con login real (lista, detalle, ejecución por WebSocket y reglas): las únicas violaciones fueron la prueba de zod (varias, una por validador que intenta compilar) y el avatar por defecto servido desde `i1.wp.com`, que se agregó a `img-src` junto con `i0` e `i2`.
- **Opciones descartadas:** headers solo a nivel `server` (se pierden en `/api/` y en cualquier location con `add_header`); headers en el nginx de la UI (no cubren `/api/` ni las páginas de error del proxy); `img-src https:` (más simple, pero abre cualquier origen); `'unsafe-eval'` para callar a zod; CSP enforced de entrada.
- **Verificación:** `scripts/nginx-https-check.sh` (job `nginx-https` de `e2e.yml`) levanta el proxy con un certificado autofirmado y chequea `nginx -t`, los headers en `/`, `/api/` y la página 502, los tres casos de la CSP, el redirect y el desafío ACME.

### H2 · Variables nuevas pasadas por el stack sin romper las imágenes actuales
- **Decisión:** `INTERNAL_API_TOKEN` a snippet-service, permission-service, language-service, language-worker y assets-service; `AUTH_SCOPES_MODE` (default `report`) a snippet-service; `INGSIS_EXECUTION_TIMEOUT` (default `10s`) a language-service y language-worker. Las imágenes actuales ignoran variables desconocidas, así que este cambio puede ir antes que los servicios. El e2e usa un token fijo de prueba y `AUTH_SCOPES_MODE=report` (identifica con `X-User-Id`, sin scopes); el compose local, un token de ejemplo.
- **Consecuencias:** el token queda visible en `docker service inspect` para quien tenga acceso a Docker en la VM, igual que las contraseñas de las bases. Swarm secrets lo evitaría, pero requiere que las apps lean un archivo (`*_FILE`) y el contrato es por variable de entorno.

- **Corrección de paso (`JAVA_TOOL_OPTIONS`):** language-worker y assets-service (stack, compose y e2e) definían `JAVA_TOOL_OPTIONS=-XX:MaxRAMPercentage=75`, que **reemplaza** el `JAVA_TOOL_OPTIONS=-javaagent:/opt/newrelic/newrelic.jar` de la imagen base de `monitoring-config`: esos dos servicios nunca cargaban el agente de New Relic (no había transacciones `Worker/<tipo>` ni datos de assets-service). Ahora es `-javaagent:/opt/newrelic/newrelic.jar -XX:MaxRAMPercentage=75`, con un comentario en cada archivo. Cualquier servicio que defina `JAVA_TOOL_OPTIONS` tiene que repetir el `-javaagent`.

### H3 · `INTERNAL_API_TOKEN` generado en la VM y rotado con un redeploy conjunto
- **Decisión:** `scripts/set-internal-token.sh` genera 32 bytes aleatorios en hex (`openssl rand -hex 32`, o `/dev/urandom`) y escribe `INTERNAL_API_TOKEN='...'` en el `.env` de la VM conservando modo y owner, de forma atómica y sin imprimir el valor. Si ya hay uno no hace nada, salvo con `--rotate`.
- **Rotación:** los receptores aceptan un solo token, así que snippet-service, permission-service, language-service, language-worker y assets-service se redespliegan juntos (un deploy del stack). Mientras se reinician hay unos segundos de 401 internos. Aceptar dos tokens a la vez (actual y anterior) daría rotación sin corte, pero agrega complejidad en cuatro servicios para algo que se rota a mano y rara vez.

### H4 · El deploy de infra conserva las imágenes de los servicios
- **Contexto:** `docker-stack.yml` usa `${X_IMAGE:-ghcr.io/...:latest}` y los CD de cada servicio hacen `docker service update --image <repo>:<sha7>`. Cada `docker stack deploy` de infra volvía los servicios al tag flotante (`:latest`/`:dev`) y pisaba lo que había desplegado el CD (visto el 2026-11-29).
- **Opciones:** (A) antes del deploy, exportar la imagen que corre cada servicio si el `.env` no la fija; (B) GitOps: los CD commitean el tag en este repo y el stack es la única fuente de verdad; (C) sacar los defaults (`${X_IMAGE:?}`) y obligar a fijar todo en el `.env`.
- **Decisión:** A, en `scripts/stack-deploy.sh` (lo usa `deploy.yml` y sirve para deploys manuales). Por cada servicio de aplicación: si el `.env` define `<X>_IMAGE`, manda (con aviso si es `:latest` o `:dev`); si no, se exporta la imagen de la `Spec` actual (`docker service inspect`, con digest); si el servicio no existe (primer deploy), queda el default. `language-worker` pasa a tener `LANGUAGE_WORKER_IMAGE` (si falta, toma `LANGUAGE_SERVICE_IMAGE`) para que un rollback de uno solo no se deshaga. Si Docker no responde o falla el `inspect` de un servicio existente, el deploy se aborta en vez de caer al default.
- **Por qué no B:** es lo más auditable, pero cada deploy de servicio pasaría a ser un commit en infra hecho desde otro repo (token con escritura cruzada, carreras de merge) y cambia los cinco CD. Queda como evolución. **Por qué no C:** obliga a editar el `.env` de la VM en cada deploy de servicio y sigue revirtiendo a lo que diga un `.env` viejo.
- **Consecuencias:** las líneas `*_IMAGE` del `.env` de las VMs se comentan (si no, siguen fijando `:dev`/`:latest`). Queda una ventana de segundos entre el `inspect` y el deploy en la que un CD que corra a la vez puede ser pisado (no hay lock compartido entre repos). Un deploy de infra todavía reinicia los servicios cuya Spec cambió (p. ej. env nuevas), pero con la misma imagen.

### H5 · Rollback con script, workflow manual y runbook
- **Decisión:** `scripts/rollback.sh <servicio> [<tag>]` (sin tag: `docker service rollback`; con tag: `docker pull` + `docker service update --with-registry-auth --image ghcr.io/tp1-2-ingsis/<imagen>:<tag>`), el workflow manual `rollback.yml` (ambiente, servicio, tag opcional; mismo SSH que el deploy y su mismo grupo de concurrencia) y el runbook [`docs/rollback.md`](rollback.md).
- **Detalles:** el script se niega a hacer `docker service rollback` si la Spec anterior tiene la misma imagen (el último cambio fue de configuración y revertirlo desharía env); `language` revierte web y worker juntos; el workflow manda el script de su checkout por stdin, así no depende del clon de la VM.
- **Consecuencias:** el próximo push del repo del servicio deshace el rollback (hay que revertir el commit malo). Las migraciones de Snippets (Flyway) son solo hacia adelante: el runbook explica cuándo volver atrás es seguro.

### H6 · Healthchecks de Swarm y rollback automático
- **Contexto:** sin healthchecks Swarm solo veía tareas que morían; un deploy roto quedaba a medias (`failure_action: pause` por defecto) y el CD del servicio no se enteraba.
- **Decisión:** healthchecks en snippet-service, permission-service, language-service y assets-service (`curl -fsS http://localhost:8080/actuator/health/liveness`; `curl` viene de la imagen base de `monitoring-config`), en ui (`wget` de busybox a `http://127.0.0.1/`) y en el proxy (`wget` a `/nginx-health` en el puerto 80, solo desde `127.0.0.1`: no depende del certificado ni de los upstreams). language-worker usa el mismo chequeo: en modo worker la app solo sirve Actuator en 8080, y su liveness cae si el hilo consumidor de Redis muere o si quedan hilos del motor trabados tras un timeout, así que Swarm reinicia la réplica en vez de dejarla viva sin consumir (update de a una réplica, stop-first). `update_config`: `parallelism: 1`, `delay: 10s`, `failure_action: rollback`, `monitor: 60s`; `rollback_config`: mismo orden, `failure_action: pause` (si el rollback también falla, se frena en vez de oscilar).
- **Números (JVM):** `interval: 15s` (una tarea nueva pasa a healthy a lo sumo 15 s después de estar lista; el costo de un `curl` cada 15 s es despreciable); `timeout: 10s` (liveness responde en milisegundos, 10 s solo se excede con la VM ahogada en swap o GC, y no queremos matar por pausas cortas); `retries: 5` (75 s o más sin respuesta antes de reemplazar la tarea, para no sumar reinicios cuando la VM ya está corta de memoria); `start_period: 240s` (peor caso: varias JVM con el agente de New Relic arrancando a la vez en una VM de 4 GB con ~12 contenedores, p. ej. tras un reboot o un deploy de infra; las fallas en ese período no cuentan y el primer éxito lo termina, así que no demora los deploys sanos, solo la detección de una imagen que nunca queda healthy). ui y proxy: `30s/5s/3`, `start_period: 10s`.
- **Liveness y no readiness:** el healthcheck de Swarm decide matar la tarea. Si usara readiness, una caída de la base o de Redis reiniciaría en cadena todos los servicios. La readiness la usa el monitor de Synthetics.
- **stop-first vs start-first:** start-first levanta la tarea nueva antes de bajar la vieja (sin corte) pero suma una copia en memoria. Con ~1 GB libre por VM, y como un deploy de infra puede actualizar varios servicios a la vez, dos o tres JVM extra (~0,5 GB cada una) llevarían la VM a swap u OOM. Decisión: start-first en proxy y ui (nginx, unos MB; el routing mesh reparte los puertos publicados entre las dos tareas del proxy) y en snippet-service (es la puerta de `/api`, sin él toda la app cae durante el arranque, y una JVM extra entra en el margen); stop-first en permission-service, language-service y assets-service (internos, un minuto sin ellos solo afecta a las operaciones que los usan).
- **Consecuencias:** un deploy que no queda healthy vuelve solo a la Spec anterior y el CD (`--detach=false`) termina en `rollback_completed`. El deploy de infra espera hasta ~6 min la convergencia (las tareas cuentan recién healthy). Con start-first, la versión vieja y la nueva de snippet-service conviven unos segundos contra la misma base: las migraciones tienen que ser compatibles con la versión anterior (lo mismo que exige un rollback). Este cambio va después de que los servicios publiquen Actuator y de que la imagen base tenga `curl`: con las imágenes viejas el healthcheck fallaría y Swarm revertiría todo.
- **e2e:** `docker-compose.e2e.yml` no replica los healthchecks porque baja imágenes publicadas (no las construye). El smoke test agrega `GET /api/actuator/health` (200, `UP`) y los PRs a `dev` corren contra las imágenes `:dev`, que son las que tienen Actuator antes de promover a `main`.
