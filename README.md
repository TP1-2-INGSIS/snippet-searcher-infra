# Snippet Searcher - Infraestructura y Reverse Proxy

Repositorio central de orquestación, infraestructura de red y proxy reverso (Ingress) para el sistema **Snippet Searcher**.

---

## Documentación

- [Arquitectura](docs/arquitectura.md): diagrama de componentes y despliegue.
- [Diagramas de secuencia](docs/secuencias.md): los flujos principales.
- [User stories](docs/user-stories.md): las 16 US y cómo las cubre el sistema.
- [Decisiones de diseño](docs/decisiones.md): ADR.
- [Rollback](docs/rollback.md): runbook para volver un servicio a una imagen anterior.

## 1. Arquitectura de Red y Topología de Servicios

Siguiendo las pautas de las **Clases 05 (Docker Swarm)**, **06 (HTTPS)** y **07 (Reverse Proxy)**:

```mermaid
flowchart TD
    Client["🌐 Cliente Web / Navegador"]
    
    subgraph Host ["Máquina Virtual / Host Cloud (Azure)"]
        subgraph Ingress ["Punto de Entrada Único (Reverse Proxy)"]
            RP["🛡️ NGINX Reverse Proxy<br/>(Puertos públicos: 80 / 443)"]
        end

        subgraph Overlay ["Red Interna de Docker Swarm ('backend')"]
            UI["📦 printscript-ui (Runner)<br/>(Puerto interno: 80)"]
            SS["📦 snippet-service (Core API)<br/>(Puerto interno: 8080)"]
            LS["📦 language-service (Engine)<br/>(Puerto interno: 8080)"]
            PS["📦 permission-service (Authz)<br/>(Puerto interno: 8080)"]
            LW["⚙️ language-worker x2<br/>(APP_MODE=worker)"]
            RD[("🗄️ redis<br/>(Streams, puerto interno 6379)")]
            Certbot["🤖 Certbot (Let's Encrypt)<br/>(Daemon de renovación)"]
        end
    end

    Client -- "HTTP / HTTPS" --> RP
    
    RP -- "location /" --> UI
    RP -- "location /api/ (REST + WebSockets)" --> SS
    RP -- "location /.well-known/acme-challenge/" --> Certbot
    
    SS -- "HTTP interno" --> LS
    SS -- "HTTP interno" --> PS
    SS -- "tasks:printscript" --> RD
    RD -- "tasks:printscript" --> LW
    LW -- "tasks:results" --> RD
```

### Ventajas del Esquema de Ingress:
1. **Un solo puerto expuesto:** Solo el NGINX Reverse Proxy expone puertos al mundo exterior. Ningún microservicio de backend ni base de datos abre puertos en el host.
2. **Cero fricción de CORS (Same-Origin):** La UI y las APIs de backend se sirven bajo el mismo dominio/origen, eliminando preflights y bloqueos de seguridad del navegador.
3. **WebSockets habilitados:** Configuración optimizada con `Upgrade` y `Connection` para soportar la terminal interactiva de ejecución de PrintScript (US #10).
4. **Desacoplamiento total:** Cada microservicio (`printscript-ui`, `snippet-service`, etc.) produce su propio artefacto/imagen Docker y se orquesta declarativamente aquí.

---

## 2. Estructura del Repositorio

```
snippet-searcher-infra/
├── nginx/
│   ├── conf.d/
│   │   ├── default.conf         # Configuración base HTTP y ruteo (/ y /api/)
│   │   ├── ssl.conf.template    # Plantilla HTTPS con terminación TLS Let's Encrypt (usa ${DOMAIN})
│   │   └── security-headers.conf.template # HSTS, CSP y demás headers (se incluye en cada location HTTPS)
│   ├── entrypoint.sh            # Arranque del proxy: renderiza la config y recarga cada 6 h
│   ├── render-conf.sh           # HTTPS si existe el certificado de $DOMAIN, si no HTTP
│   └── errors/
│       ├── 404.html             # Página de error corporativa 404
│       └── 502.html             # Página de error 502 (Bad Gateway / upstream caído)
├── scripts/
│   ├── bootstrap-vm.sh          # Prepara una VM nueva de punta a punta (lo corre cloud-init desde terraform/)
│   ├── init-letsencrypt.sh      # Script de inicialización de certificados con DuckDNS
│   ├── install-newrelic-infra.sh # Instala/desinstala el agente de infraestructura de New Relic en la VM
│   ├── stack-deploy.sh          # docker stack deploy conservando la imagen que corre cada servicio (lo usa deploy.yml)
│   ├── set-internal-token.sh    # Genera (o rota con --rotate) INTERNAL_API_TOKEN en el .env de la VM
│   ├── rollback.sh              # Rollback de un servicio: Spec anterior o un tag (docs/rollback.md)
│   └── nginx-https-check.sh     # CI: valida la plantilla HTTPS y los headers de seguridad
├── terraform/                   # VMs dev/prod, red y storage en Azure (ver terraform/README.md)
├── docker-stack.yml             # Despliegue en Docker Swarm (Overlay network + Swarm Configs)
├── docker-compose.yml           # Despliegue local para desarrollo sin Swarm
├── .env.dev.example             # Plantilla del .env de la VM de dev
├── .env.prod.example            # Plantilla del .env de la VM de prod
├── .github/workflows/
│   ├── deploy.yml               # CD: push a dev/main -> scripts/stack-deploy.sh por SSH
│   ├── rollback.yml             # Rollback manual de un servicio (workflow_dispatch)
│   └── e2e.yml                  # E2E completo (PRs a main y dev) + chequeo de nginx HTTPS
└── README.md
```

---

## 3. Guía de Ejecución

### Opción A: Desarrollo Local (Docker Compose)
Para probar todo el entorno en tu máquina local sin necesidad de inicializar un cluster Swarm:

1. Configurar variables de entorno:
   ```sh
   cp .env.dev.example .env
   ```
2. Levantar los servicios:
   ```sh
   docker compose up -d
   ```
3. Acceder a:
   * **Frontend:** `http://localhost/`
   * **API de Snippets:** `http://localhost/api/`

### Variables de Auth0

Se definen en `.env` (ver `.env.dev.example` y `.env.prod.example`) y las consumen `docker-compose.yml` y `docker-stack.yml`:

| Variable | Servicio | De dónde sale en Auth0 |
|---|---|---|
| `AUTH0_ISSUER_URI` | snippet-service | `https://<dominio-del-tenant>/` (con la barra final) |
| `AUTH0_AUDIENCE` | snippet-service | *Identifier* de la API (APIs > tu API) |
| `AUTH0_DOMAIN` | permission-service | Dominio del tenant, sin `https://` |
| `AUTH0_MGMT_CLIENT_ID` / `AUTH0_MGMT_CLIENT_SECRET` | permission-service | Aplicación *Machine-to-Machine* autorizada sobre la Management API con el permiso `read:users` |

Flags fijos (no vienen de `.env`):

* compose/stack: `AUTH_HEADER_IDENTITY_ENABLED=false` (snippet-service exige un JWT válido) y `USERS_PROVIDER=auth0` (permission-service).
* `docker-compose.e2e.yml`: `AUTH_HEADER_IDENTITY_ENABLED=true` y `USERS_PROVIDER=none`, así el smoke test sigue identificando usuarios con `X-User-Id` sin necesitar Auth0.

### Redis, workers y streams

El procesamiento asíncrono (lint/format masivo al cambiar reglas, US12/US15) usa **Redis Streams**:

| Servicio | Rol |
|---|---|
| `redis` | `redis:7-alpine` con AOF (`--appendonly yes`), `--maxmemory-policy noeviction` (los streams nunca se desalojan) y volumen `redis_data`. Solo en la red interna: no publica puertos. En e2e usa `tmpfs` y sin AOF. |
| `language-service` | `APP_MODE=web`: solo atiende REST. Recibe `REDIS_URL` por si más adelante publica tareas. |
| `language-worker` | Misma imagen que `language-service` con `APP_MODE=worker`. Consume `tasks:printscript` (consumer group `language-workers`) y publica en `tasks:results`. 2 réplicas en el stack, 1 en compose/e2e. |
| `snippet-service` | Publica una tarea por snippet en `tasks:printscript` y consume `tasks:results`. Lee `REDIS_URL`. |

- `REDIS_URL=redis://redis:6379` en `snippet-service`, `language-service` y `language-worker`.
- Variables opcionales de Language: `REDIS_STREAM_TASKS`, `REDIS_STREAM_RESULTS`, `REDIS_STREAM_GROUP`, `REDIS_STREAM_CONSUMER`.
- **Consumer name:** en el stack, `REDIS_STREAM_CONSUMER=worker-{{.Task.Slot}}` (Swarm expande la plantilla en `environment` al crear cada tarea), así cada réplica tiene un nombre único (`worker-1`, `worker-2`). En compose/e2e es `worker-1`.
- **Memoria (stack):** redis 256M (con `--maxmemory 200mb`, así rechaza escrituras en vez de morir por OOM), worker 768M con `JAVA_TOOL_OPTIONS=-XX:MaxRAMPercentage=75` para que la JVM respete el límite.
- **Orden de despliegue:** Redis primero y workers después. En compose se garantiza con `depends_on` + healthcheck. En Swarm `depends_on` se ignora: los workers reintentan hasta que Redis responde (`restart_policy: any`); si es la primera vez, conviene `docker service scale snippet-searcher_language-worker=0` antes y volver a 2 cuando `snippet-searcher_redis` esté `1/1`.
- Inspeccionar los streams: `docker compose exec redis redis-cli XINFO GROUPS tasks:printscript`.

### Assets, assets-db y Azurite

El contenido de los snippets vive en **Assets** (blobs en Azure Blob Storage). Servicios nuevos, todos solo en la red interna (sin puertos publicados):

| Servicio | Detalle |
|---|---|
| `assets-service` | Imagen `ASSETS_SERVICE_IMAGE` (`:dev` en dev, `:latest` en prod). Escucha en el puerto 8080. Memoria 512M con `JAVA_TOOL_OPTIONS=-XX:MaxRAMPercentage=75`. El CD del repo Assets despliega `snippet-searcher_assets-service`. |
| `assets-db` | `postgres:16-alpine`, volumen `assets_db_data` (tmpfs en e2e). Credenciales `ASSETS_DB_USER` / `ASSETS_DB_PASSWORD`. |
| `azurite` | `mcr.microsoft.com/azure-storage/azurite:3.34.0`, solo servicio blob (puerto 10000), volumen `azurite_data`, 256M. Siempre presente en el stack. |

- Variables de `assets-service` (los nombres que lee la app): `SPRING_PROFILES_ACTIVE`, `SPRING_DATASOURCE_URL`, `SPRING_DATASOURCE_USERNAME`, `SPRING_DATASOURCE_PASSWORD`, `AZURE_STORAGE_CONNECTION_STRING`, `AZURE_STORAGE_CONTAINER`.
- `snippet-service` recibe `ASSETS_SERVICE_URL=http://assets-service:8080` (lo consumira SNIP-4) y `SNIPPET_STORAGE=assets`, que elige donde guarda el contenido (`assets` o `database`; el default de la app es `database`). Las imagenes viejas de Snippets ignoran ambas variables.
- **Dev y e2e:** `AZURE_STORAGE_CONNECTION_STRING` apunta al host `azurite` (en `.env.dev.example` hay un comentario con la forma de armarla con la cuenta publica de desarrollo de Azurite). El e2e usa una cuenta descartable propia, definida en `docker-compose.e2e.yml`.
- **Prod:** `AZURE_STORAGE_CONNECTION_STRING` en el `.env` de la VM es la de la cuenta real de Azure (paso manual **M7**: crear el storage account y el container, y copiar la connection string desde las Access keys). Assets crea el container si no existe, pero conviene crearlo antes con el mismo nombre que `AZURE_STORAGE_CONTAINER` (`snippets`). En prod `azurite` queda levantado sin uso.
- El smoke e2e ejercita Assets de forma indirecta: con `SNIPPET_STORAGE=assets` crear, leer y descargar snippets pasa por Assets/Azurite.

---

### Opción B: Despliegue en Docker Swarm (VM dev / prod)
Ver el runbook completo en la sección 5. En resumen, en la VM:

```sh
docker swarm init                                   # una sola vez
./scripts/stack-deploy.sh                           # carga el .env y despliega sin cambiar imagenes
docker stack services snippet-searcher
docker stack ps snippet-searcher --no-trunc
```

> [!NOTE] Inmutabilidad de Swarm Configs
> Las páginas de error se distribuyen mediante `configs` de Swarm. Si modificas `nginx/errors/*.html`, debes **incrementar el sufijo de versión en `docker-stack.yml`** (ej. de `_v1` a `_v2`). La config de nginx (`nginx/conf.d`) en cambio se monta desde el repo clonado en la VM y se renderiza al arrancar el proxy: para aplicar un cambio basta con `docker service update --force snippet-searcher_proxy` (o un nuevo deploy).

---

## 4. Ambientes (dev y prod)

| | dev | prod |
|---|---|---|
| Branch | `dev` | `main` |
| VM | VM de dev (su propio Swarm) | VM de prod (su propio Swarm) |
| Dominio | `<grupo>-dev.duckdns.org` | `<grupo>-prod.duckdns.org` |
| Tag que despliega el CD de cada servicio | `dev-<sha7>` | `<sha7>` |
| Plantilla de `.env` | `.env.dev.example` | `.env.prod.example` |
| Secret de host | `DEV_HOST` | `PROD_HOST` |

* Ambas VMs usan el mismo nombre de stack (`snippet-searcher`) y el mismo `docker-stack.yml`; todo lo específico del ambiente (dominio, credenciales, Auth0, token interno) sale de variables del `.env`. Las imágenes las despliega el CD de cada servicio (ver *Imágenes en un deploy de infra*).
* **Cada VM tiene su propio `.env`**, copiado de la plantilla que corresponde. El `.env` nunca se commitea ni viaja por GitHub: vive solo en la VM.
* Los valores de Auth0 (`AUTH0_ISSUER_URI`, `AUTH0_AUDIENCE`, `AUTH0_DOMAIN`, credenciales M2M) pueden ser distintos por ambiente (o iguales si se usa un solo tenant/API).

### Renovación de certificados
El stack incluye el servicio `certbot` (`certbot renew` cada 12 h contra el webroot `certbot_www` y el volumen `certbot_conf`, compartidos con nginx; Let's Encrypt solo renueva si faltan menos de 30 días). El proxy vuelve a renderizar su configuración y recarga nginx **cada 6 h** (`nginx/entrypoint.sh`), por lo que toma los certificados renovados sin intervención. Para forzar una recarga: `docker service update --force snippet-searcher_proxy`.

### Deploy automático (`.github/workflows/deploy.yml`)
* Push a `dev` despliega dev; push a `main` despliega prod; `workflow_dispatch` permite elegir el ambiente.
* El workflow se conecta por SSH a la VM (secrets `DEPLOY_SSH_KEY`, `DEPLOY_USER`, `DEV_HOST`/`PROD_HOST`), actualiza el repo clonado en `~/snippet-searcher-infra` con `git fetch` + `git checkout -B <branch> origin/<branch>` (dev -> `dev`, prod -> `main`) y corre `scripts/stack-deploy.sh`, que carga el `.env` de la VM y ejecuta `docker stack deploy -c docker-stack.yml --with-registry-auth snippet-searcher`.
* Si falta alguno de los secrets, el job **se saltea con un aviso** (no falla).
* Los repos de cada servicio, al publicar imagen, actualizan solo su servicio con `docker service update --with-registry-auth --image ... snippet-searcher_<servicio>`.

### Imágenes en un deploy de infra
Un deploy de infra **no cambia la imagen** de los servicios de aplicación (`ui`, `snippet-service`, `language-service`, `language-worker`, `permission-service`, `assets-service`). `scripts/stack-deploy.sh`, por cada uno:

1. si el `.env` define su variable (`UI_IMAGE`, `SNIPPET_SERVICE_IMAGE`, `LANGUAGE_SERVICE_IMAGE`, `LANGUAGE_WORKER_IMAGE`, `PERMISSION_SERVICE_IMAGE`, `ASSETS_SERVICE_IMAGE`), usa ese valor (pin explícito; avisa si es `:latest` o `:dev`). `LANGUAGE_WORKER_IMAGE` toma `LANGUAGE_SERVICE_IMAGE` si no está;
2. si no, exporta la imagen que corre hoy (`docker service inspect`, con digest): la que dejó su CD o un rollback;
3. si el servicio no existe (primer deploy), usa el default del stack (`:latest`).

Por eso en el `.env` de las VMs las líneas `*_IMAGE` van **comentadas** (ver las plantillas). `./scripts/stack-deploy.sh --dry-run` muestra qué imagen usaría cada servicio sin desplegar. Antes, cada deploy de infra volvía los servicios al tag flotante y pisaba el `<sha7>` del CD (decisión H4).

### Rollback
Actions > *Rollback* (ambiente, servicio y tag opcional) o `./scripts/rollback.sh <servicio> [<tag>]` en la VM. Cuándo hacerlo, cómo encontrar el tag anterior, verificación y el cuidado con las migraciones de Snippets: [docs/rollback.md](docs/rollback.md).

---

## 5. Runbook: puesta en marcha manual (una vez por ambiente)

> [!TIP]
> **Automatizado:** [`terraform/`](terraform/README.md) crea las dos VMs, la red y el storage account, y corre los pasos 0 a 7 solo (`scripts/bootstrap-vm.sh` por cloud-init y `terraform/sync-github-secrets.sh` para los secrets). Este runbook queda como referencia y para arreglar una VM a mano.

Repetir los pasos 1 a 6 para la VM de dev y para la de prod.

> [!IMPORTANT]
> * La rama `dev` de este repo debe existir antes del primer deploy de dev (la crea el orquestador/equipo, no el workflow).
> * La VM de dev no puede desplegar hasta que existan las imágenes `:dev`, es decir, después de mergear los PRs de CICD y de hacer un primer push a la rama `dev` de cada servicio. Hasta entonces usar tags existentes en su `.env`.
> * El `.env` de **cada VM** necesita el dominio y los valores de Auth0 de **ese** ambiente.
> * El `.env` se carga con `. ./.env` (shell): **todos los valores van entre comillas simples**, p. ej. `AUTH0_MGMT_CLIENT_SECRET='a$b#c&d e'`. Una comilla simple dentro del valor se escribe `'\''`. Esto evita que `$`, `#`, `&`, espacios o comillas se interpreten.

0. **Generar una vez el par SSH de deploy** (en tu máquina): `ssh-keygen -t ed25519 -f deploy_key -N ""`. La pública (`deploy_key.pub`) va en `authorized_keys` de ambas VMs; la privada será el secret `DEPLOY_SSH_KEY` (paso 7). Opcional, recomendado: `ssh-keyscan <host> > known_hosts_<env>` para el secret `DEPLOY_KNOWN_HOSTS`.
1. **Crear la VM** (Azure, Ubuntu LTS):
   * Instalar Docker: `curl -fsSL https://get.docker.com | sh` y `sudo usermod -aG docker $USER` (reconectar la sesión).
   * Iniciar Swarm: `docker swarm init` (si hay varias IPs, `--advertise-addr <ip-publica-o-privada>`).
   * Agregar swap (la VM tiene poca RAM):
     ```sh
     sudo fallocate -l 2G /swapfile && sudo chmod 600 /swapfile
     sudo mkswap /swapfile && sudo swapon /swapfile
     echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
     ```
   * Network Security Group: abrir entrada TCP **22, 80 y 443**.
   * Agregar la clave pública SSH del deploy (generada en el paso 0) a `~/.ssh/authorized_keys` del usuario `DEPLOY_USER`.
2. **DuckDNS** ([duckdns.org](https://www.duckdns.org)): crear `<grupo>-dev` y `<grupo>-prod`, cada uno apuntando a la IP pública de su VM. Verificar con `dig +short <grupo>-dev.duckdns.org`.
3. **Clonar el repo de infra** en la VM (en el home del usuario de deploy) y elegir el branch:
   ```sh
   git clone https://github.com/TP1-2-INGSIS/snippet-searcher-infra.git ~/snippet-searcher-infra
   cd ~/snippet-searcher-infra
   git checkout dev        # en la VM de prod: main
   ```
4. **Crear el `.env`** desde la plantilla del ambiente y completarlo (dominio, email de Let's Encrypt, contraseñas de BD, Auth0, New Relic):
   ```sh
   cp .env.dev.example .env      # en prod: .env.prod.example
   nano .env
   ```
   Poner los valores entre comillas simples (ver la nota de arriba): `CLAVE='valor'`. Dejar comentadas las líneas `*_IMAGE` (ver sección 4). Generar el token interno (no se completa a mano):
   ```sh
   ./scripts/set-internal-token.sh
   ```
5. **Login en GHCR** con un PAT (classic) con permiso `read:packages`:
   ```sh
   echo "$GHCR_PAT" | docker login ghcr.io -u <usuario-github> --password-stdin
   ```
   Queda guardado en la VM y `--with-registry-auth` lo propaga al Swarm.
6. **Certificado HTTPS** (despliega el stack en HTTP, pide el certificado con webroot y activa TLS):
   ```sh
   ./scripts/init-letsencrypt.sh
   ```
   A partir de ahí la renovación es automática (ver sección 4).
7. **Secrets de organización en GitHub** (Org → Settings → Secrets and variables → Actions; dar acceso al repo `snippet-searcher-infra` y a los repos de los servicios):
   * `DEPLOY_SSH_KEY`: contenido de la clave privada `deploy_key` generada en el paso 0.
   * `DEPLOY_KNOWN_HOSTS` (opcional): líneas `known_hosts` de las VMs (salida de `ssh-keyscan`, verificada) para fijar la host key. Sin él, el workflow usa `ssh-keyscan` con un warning.
   * `DEPLOY_USER`: usuario SSH de las VMs.
   * `DEV_HOST` y `PROD_HOST`: IP o hostname de cada VM (puede ser el dominio DuckDNS).
8. **Auth0** (Applications → tu SPA → Settings), para **cada** dominio (`https://<grupo>-dev.duckdns.org` y `https://<grupo>-prod.duckdns.org`), agregarlo a:
   * *Allowed Callback URLs*
   * *Allowed Logout URLs*
   * *Allowed Web Origins*

   (Valores separados por coma; mantener `http://localhost:5173` para desarrollo local.)
9. **Primer deploy**: si el paso 6 ya dejó el stack corriendo, los siguientes los hace el workflow. Para uno manual: Actions → *Deploy* → *Run workflow* → elegir ambiente. O por SSH: `cd ~/snippet-searcher-infra && ./scripts/stack-deploy.sh`.
10. **Verificación**:
    ```sh
    docker stack services snippet-searcher          # todas las réplicas N/N
    docker service logs snippet-searcher_proxy --tail 20
    curl -I http://<dominio>                        # 301 -> https
    curl -I https://<dominio>                       # 200 (UI) con Strict-Transport-Security y Content-Security-Policy(-Report-Only)
    curl -s -o /dev/null -w '%{http_code}\n' https://<dominio>/api/languages   # 401 sin token (200 si hay identidad por header)
    curl -s https://<dominio>/api/actuator/health   # {"status":"UP"}
    docker run --rm -v snippet-searcher_certbot_conf:/etc/letsencrypt certbot/certbot certificates
    ./scripts/e2e-smoke-test.sh https://<dominio>   # opcional, si el ambiente lo soporta
    ```


---

## Cobertura del e2e

`scripts/e2e-smoke-test.sh` (24 pasos, corre en `.github/workflows/e2e.yml` contra el stack de `docker-compose.e2e.yml` con imagenes `:latest`; los checks nuevos de US9/US16 requieren la imagen de snippet-service publicada con esos cambios) cubre: UI y proxy, lenguajes, CRUD de snippets, listado y detalle, descarga, compartir y permisos (404/403/409), tests de snippets y su ejecucion, reglas de lint y formato, y los flujos nuevos:

* **Health:** `GET /api/actuator/health` por el proxy, sin identidad, responde 200 con `status: UP` (paso 14). Los PRs a `dev` corren contra las imágenes `:dev`; `main` y las corridas manuales, contra `:latest`.
* **Formato a demanda:** `POST /api/snippets/format` (200 con `content`; 422 con violaciones).
* **Validacion real:** crear un snippet invalido devuelve 422 con `rule`/`line`/`column`.
* **Reglas asincronas:** `PUT /api/rules/printscript/lint` responde 202 con `queued >= 1` y el script hace polling (hasta 60 s) de `lintStatus` hasta `COMPLIANT`/`NON_COMPLIANT`: prueba el viaje por Redis y el worker.
* **Descarga:** el original es identico a lo subido (el PUT de reglas FORMAT del paso 13 va con `config {}`, asi que el formateo no cambia el texto) y la descarga formateada funciona.
* **Ejecucion interactiva:** `scripts/e2e-ws-check.py` (requiere `pip install websockets`) abre `/api/snippets/{id}/run?userId=...`, espera `input-request`, manda el input, verifica `output`, `finished` y cierre 1000; un usuario sin acceso debe recibir handshake rechazado o cierre 1008.
* **Descripcion obligatoria:** crear un snippet sin `description` devuelve 400.
* **Test run en streaming:** `scripts/e2e-ws-check.py` abre `/api/snippets/{id}/tests/{testId}/run?userId=...` y verifica que llegue al menos un `output` antes del `result`, con estado `PASSED`; con inputs insuficientes el `result` es `FAILED` ("El test no tiene suficientes inputs").
* **Auto-tests (US16):** tras `PUT /api/snippets/{id}` los tests pasan a `PENDING` y el script hace polling (hasta 60 s) hasta `PASSED`/`FAILED`.
* **Revalidacion:** `POST /api/snippets/revalidate` responde 202 `{queued}` y los estados se vuelven a resolver.

El workflow espera a que `redis`, `language-worker`, `assets-service` y `azurite` esten corriendo antes del smoke test.

## Healthchecks y updates en Swarm

| Servicio | Healthcheck | Orden de update |
|---|---|---|
| snippet-service | `curl -fsS http://localhost:8080/actuator/health/liveness` (15s / 10s / 5 reintentos, `start_period` 240s) | start-first |
| permission-service, language-service, assets-service | igual | stop-first |
| ui | `wget -q --spider http://127.0.0.1/` (30s / 5s / 3, `start_period` 10s) | start-first |
| proxy | `wget -q --spider http://127.0.0.1/nginx-health` (puerto 80, solo desde 127.0.0.1) | start-first |
| language-worker | igual (en modo worker solo sirve Actuator; liveness cae si el consumidor muere o quedan hilos del motor trabados) | stop-first, una réplica a la vez |

Todos los que tienen healthcheck usan `update_config` con `parallelism: 1`, `failure_action: rollback` y `monitor: 60s`, y `rollback_config` con `failure_action: pause`: si la tarea nueva no queda healthy, Swarm vuelve sola a la Spec anterior. Una tarea cuenta en `docker stack services` recién cuando está healthy, por eso el deploy espera hasta ~6 min. Requiere imágenes con Actuator (`/actuator/health/liveness`) y `curl` (imagen base de `monitoring-config`). Justificación de los números y de stop-first/start-first: decisión H6.

```sh
docker ps --format '{{.Names}} {{.Status}}'      # (healthy) / (health: starting)
docker inspect --format '{{json .State.Health}}' <contenedor>
```

## Headers de seguridad (nginx)

El servidor HTTPS agrega en todas las respuestas (también 4xx/5xx y páginas de error) `Strict-Transport-Security: max-age=31536000; includeSubDomains`, una CSP, `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`, `Referrer-Policy: strict-origin-when-cross-origin` y `Permissions-Policy`, y no publica la versión de nginx. Están en `nginx/conf.d/security-headers.conf.template`, que se incluye en cada location (nginx no hereda `add_header` si la location tiene uno propio): **una location nueva debe incluirlo**. Detalle y justificación: decisión H1.

| Variable (proxy) | Uso |
|---|---|
| `AUTH0_DOMAIN` | El mismo del `.env` (dominio del tenant que usa la UI, sin `https://`): origen de Auth0 en `connect-src` y `frame-src`. Si falta o es inválido, la CSP queda en report-only. |
| `CSP_MODE` | `report-only` (default): el navegador solo informa violaciones en la consola. `enforce`: las bloquea. |

**Pasar la CSP a enforce** (primero dev, después prod): con `CSP_MODE='report-only'`, abrir el sitio con la consola del navegador abierta, loguearse, recargar (renovación silenciosa de Auth0), ver el avatar, crear y ejecutar un snippet (WebSocket) y descargar uno. Si no hay violaciones `[Report Only]` (salvo la de zod con `'unsafe-eval'`, esperada), poner `CSP_MODE='enforce'` en el `.env` de la VM y redesplegar (Actions > *Deploy*). Para volver atrás, `CSP_MODE='report-only'` y redesplegar. Un origen nuevo (p. ej. avatares de otro social login) se agrega en la plantilla.

La config de nginx se monta desde el clon de la VM: un cambio en `nginx/` se aplica cuando el proxy se reinicia (un deploy que cambie su Spec o `docker service update --force snippet-searcher_proxy`) o en la recarga de cada 6 h.

## Autenticación interna (`INTERNAL_API_TOKEN`)

snippet-service manda el header `X-Internal-Token` en cada llamada a permission-service, language-service (HTTP y WebSocket) y assets-service, que rechazan con 401 lo que no lo trae (salvo `/actuator/health`). Las imágenes nuevas no arrancan si la variable está vacía.

* **Generarlo** (una vez por VM, antes de desplegar las imágenes que lo exigen): `cd ~/snippet-searcher-infra && ./scripts/set-internal-token.sh`. Escribe `INTERNAL_API_TOKEN='<64 hex>'` en el `.env` (conserva modo y owner) y no imprime el valor; si ya hay uno, no hace nada. Después, redesplegar el stack.
* **Rotarlo:** `./scripts/set-internal-token.sh --rotate` y redesplegar el stack (Actions > *Deploy* o `./scripts/stack-deploy.sh`). Rotar exige redesplegar **juntos** snippet-service, permission-service, language-service, language-worker y assets-service: cada servicio acepta un solo token, así que mientras unos tienen el nuevo y otros el viejo las llamadas internas dan 401 (unos segundos durante el deploy). Hacerlo en un momento de poco uso.
* `AUTH_SCOPES_MODE` (snippet-service, default `report`) e `INGSIS_EXECUTION_TIMEOUT` (Language, default `10s`) también se pasan desde el `.env` (ver plantillas).

## Logs de nginx

El `access_log` usa el formato `noquery` (`$request_method $path_noquery $server_protocol`), sin query string, porque el WebSocket lleva `?access_token=<JWT>`. El `error_log` esta en nivel `crit`: los errores de upstream (502, etc.) se loguean en nivel `error` con la request completa (incluido `?access_token=`), asi que no se escriben. Contrapartida: esos fallos siguen visibles por los codigos de estado del access log y por los logs propios de los servicios.

### Request id (`X-Request-ID`)

En `location /api/` (plantillas HTTP y HTTPS) nginx fija `proxy_set_header X-Request-ID $req_id` hacia `snippet-service` y devuelve el mismo valor al cliente (`add_header X-Request-ID $req_id always`, tambien en 4xx/5xx). `$req_id` es el `X-Request-ID` entrante si cumple `[A-Za-z0-9._-]{8,64}`; si no viene o es invalido, se usa el `$request_id` de nginx (32 hex). El access log lo incluye al final como `rid=<id>`, asi que se puede correlacionar una request del navegador con los logs de nginx y de los servicios. El formato sigue sin loguear la query string.

## Observabilidad (New Relic)

Los servicios Java (`snippet-service`, `language-service`, `language-worker`, `permission-service`, `assets-service`) usan la imagen base de `monitoring-config` con el agente de New Relic. Dev y prod reportan a la misma cuenta, asi que el ambiente va en el nombre y en un label:

* `NEW_RELIC_APP_NAME: "<servicio> (${NR_ENV})"`, por ejemplo `snippet-service (prod)` o `language-worker (dev)`.
* `NEW_RELIC_LABELS: "environment:${NR_ENV};service:<servicio>"`.
* `NEW_RELIC_ENVIRONMENT` **no** se usa: selecciona una seccion de `newrelic.yml` (`development`, `test`, `staging`, `production`), no etiqueta el ambiente.

**Paso manual (una vez por VM):** agregar al `.env` de cada VM la variable `NR_ENV` (esta en las plantillas `.env.*.example`): en la VM de dev `NR_ENV='dev'`, en la de prod `NR_ENV='prod'`. Si falta, el stack usa `prod` como default (y en `docker-compose.yml` local, `local`), por lo que una VM de dev sin la variable se mezclaria con prod. Despues, redeploy del stack para que los servicios tomen los nuevos nombres. Las apps anteriores sin sufijo (`snippet-service`, etc.) quedan sin datos en New Relic y se pueden borrar.

### Nivel de log por entorno

La variable `LOG_LEVEL` del `.env` de cada VM (`ERROR`, `WARN`, `INFO` o `DEBUG`; default `INFO`) fija el nivel del codigo propio de los cinco servicios. El stack la traduce a `LOGGING_LEVEL_COM_INGSIS` (snippet, permission, assets) y `LOGGING_LEVEL_INGSIS` (language-service y worker). No cambia el nivel de Spring ni de Hibernate. Dev usa `DEBUG` y prod `INFO` (ver `.env.*.example`). Para cambiarlo hay que editar el `.env` de la VM y redeployar el stack. En New Relic se filtra con `SELECT * FROM Log WHERE level = 'DEBUG'`.

### Agente de infraestructura de New Relic (por VM)

Complementa al APM de los servicios: el agente `newrelic-infra` corre en el host (Ubuntu) de cada VM, no en el stack, y se instala a mano con `scripts/install-newrelic-infra.sh`. No toca Docker, el stack, el `.env` ni el repo clonado.

**Que recolecta:**

| Evento | Contenido |
|---|---|
| `SystemSample` | CPU, memoria, swap, load average del host |
| `StorageSample` | uso de disco y I/O por filesystem |
| `NetworkSample` | trafico, paquetes y errores por interfaz |
| `ContainerSample` | CPU, memoria e I/O de cada contenedor Docker (el agente detecta Docker solo, en modo root) |

**Nombres y atributos (los dashboards y alertas de New Relic filtran por estos):**

* `display_name`: `snippet-searcher-<env>` (`snippet-searcher-dev` / `snippet-searcher-prod`).
* `custom_attributes`: `environment: <env>` y `project: snippet-searcher`.

El script escribe `/etc/newrelic-infra.yml` (modo 600) con la `NEW_RELIC_LICENSE_KEY` del `.env` de la VM (nunca la imprime), instala el paquete desde el repo apt oficial segun el codename de Ubuntu, y habilita y reinicia el servicio. Antes de instalar verifica que haya al menos 300 MB de memoria disponible y que `/` este por debajo del 90 % (`--force` omite estos chequeos). Es idempotente: se puede volver a correr.

**Instalar** (desde tu maquina, copiar el script y correrlo en cada VM; `<usuario>` y `<host>` son los de `DEPLOY_USER` y `DEV_HOST`/`PROD_HOST`):

```sh
# dev
scp scripts/install-newrelic-infra.sh <usuario>@<host-dev>:~/snippet-searcher-infra/scripts/
ssh <usuario>@<host-dev> 'cd ~/snippet-searcher-infra && sudo ./scripts/install-newrelic-infra.sh dev'

# prod
scp scripts/install-newrelic-infra.sh <usuario>@<host-prod>:~/snippet-searcher-infra/scripts/
ssh <usuario>@<host-prod> 'cd ~/snippet-searcher-infra && sudo ./scripts/install-newrelic-infra.sh prod'
```

(Si la VM ya tiene este script en su clon, basta el `sudo ./scripts/install-newrelic-infra.sh <dev|prod> [path-al-.env]`. Por defecto lee el `.env` de la raiz del repo donde esta el script (`<repo>/scripts/../.env`, no depende de `$HOME`, que con `sudo` es `/root`).)

**Verificar** (en la VM):

```sh
systemctl is-active newrelic-infra            # active
sudo journalctl -u newrelic-infra --no-pager -n 20
sudo stat -c '%a %U' /etc/newrelic-infra.yml  # 600 root
```

En New Relic: *Infrastructure > Hosts* debe aparecer `snippet-searcher-<env>` en unos minutos. Consulta NRQL de ejemplo: `FROM SystemSample SELECT average(cpuPercent) WHERE displayName = 'snippet-searcher-prod' AND environment = 'prod'` y `FROM ContainerSample SELECT count(*) FACET containerName WHERE environment = 'prod'`.

**Desinstalar** (detiene el servicio, quita el paquete, el repo apt y `/etc/newrelic-infra.yml`):

```sh
sudo ./scripts/install-newrelic-infra.sh --uninstall
```
