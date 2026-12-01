# Diagramas de secuencia

Los flujos más importantes de la plataforma. Los endpoints y mensajes son los del contrato fijado entre repos (ver [decisiones.md](decisiones.md)). Todo request a Snippets pasa antes por nginx (`/api/` → Snippets) y lleva el JWT de Auth0; para no repetirlo, los diagramas arrancan en Snippets.

## (a) Crear un snippet con validación

El usuario crea el snippet (por editor, `POST /snippets`, o por archivo, `POST /snippets/upload`). Snippets exige una `description` no vacía (400 si falta), valida el código con Language, lo lintea para fijar `lint_status`, guarda la metadata, sube el contenido a Assets y registra al owner en Permissions. Si es inválido, responde 422 con la regla, la línea y la columna. Si falla la subida a Assets o el alta del permiso, borra la metadata (y el contenido, si ya estaba subido) y responde 502. El contenido va a Assets con `SNIPPET_STORAGE=assets` (ver `ASSETS_SERVICE_URL`); con `database` queda en la columna `content`.

```mermaid
sequenceDiagram
    actor U as Usuario
    participant UI as UI
    participant S as Snippets
    participant L as Language
    participant A as Assets
    participant P as Permissions

    U->>UI: nombre, descripción (obligatoria), lenguaje, versión, código
    UI->>S: POST /api/snippets (JWT)
    S->>S: valida el JWT y extrae el sub
    S->>L: POST /languages/{lang}/validate
    alt código inválido
        L-->>S: errors [{rule, message, line, column}]
        S-->>UI: 422 INVALID_SNIPPET con details
        UI-->>U: muestra regla, línea y columna
    else código válido
        L-->>S: ok
        S->>L: POST /languages/{lang}/lint (reglas del usuario)
        L-->>S: violaciones
        S->>S: fija lint_status (COMPLIANT o NON_COMPLIANT)
        S->>S: guarda la metadata
        S->>A: POST /v1/assets/{snippetId} (contenido)
        alt falla Assets
            A-->>S: error
            S->>S: borra la metadata (compensación)
            S-->>UI: 502 DOWNSTREAM_ERROR
        else contenido guardado
            A-->>S: 201
            S->>P: POST /permissions (OWNER)
        end
        alt falla el alta del permiso
            P-->>S: error
            S->>A: DELETE /v1/assets/{snippetId}
            S->>S: borra la metadata (compensación)
            S-->>UI: 502 DOWNSTREAM_ERROR
        else ok
            P-->>S: 201
            S-->>UI: 201 con el snippet
            UI-->>U: snippet creado
        end
    end
```

## (b) Compartir con búsqueda de usuarios de Auth0

Mientras el usuario escribe (con debounce de 300 ms), la UI busca usuarios. Permissions los consulta en la Management API de Auth0. Al elegir uno, Snippets verifica con `/permissions/check` que quien comparte sea `OWNER` y registra un permiso `READ` con `POST /permissions`.

```mermaid
sequenceDiagram
    actor U as Owner
    participant UI as UI
    participant S as Snippets
    participant P as Permissions
    participant Au as Auth0 Management API

    U->>UI: escribe "ma" en el buscador
    UI->>S: GET /api/users?search=ma
    S->>P: GET /users?search=ma
    P->>Au: GET /api/v2/users?q=ma (token M2M)
    Au-->>P: usuarios (user_id, nombre, email)
    P-->>S: lista de usuarios
    S-->>UI: lista de usuarios
    UI-->>U: muestra nombre y email

    U->>UI: elige un usuario y confirma
    UI->>S: POST /api/snippets/{id}/share {userId}
    S->>P: GET /permissions/check?userId&snippetId&action=SHARE
    P-->>S: allowed (es owner)
    S->>P: POST /permissions {snippetId, userId, role READ}
    alt ya estaba compartido
        P-->>S: 409
        S-->>UI: 409 ALREADY_SHARED
    else nuevo
        P-->>S: 201
        S-->>UI: 204
    end
```

## (c) Aplicar reglas de forma asíncrona (lint y formato)

`PUT /rules/{language}/lint` (o `/format`) guarda las reglas, deja una fila de estado por snippet y publica una tarea por snippet. Responde 202 sin esperar. Los workers de Language procesan y publican resultados; Snippets los consume y actualiza el estado. La UI consulta el listado y ve `pending` hasta que llega el resultado.

```mermaid
sequenceDiagram
    actor U as Admin
    participant UI as UI
    participant S as Snippets
    participant DB as snippets-db
    participant R as Redis Streams
    participant W as Language worker
    participant C as Consumidor de resultados (Snippets)

    U->>UI: habilita o deshabilita reglas
    UI->>S: PUT /api/rules/{lang}/lint
    S->>DB: guarda reglas, marca los snippets en PENDING
    loop un evento por snippet
        S->>R: XADD tasks:printscript (TaskEvent LINT, contentHash)
    end
    S-->>UI: 202 Accepted
    UI->>S: GET /api/snippets (polling)
    S-->>UI: estado pending

    R->>W: XREADGROUP (tasks:printscript)
    W->>W: corre el motor sobre el contenido
    alt la tarea se procesa
        W->>R: XADD tasks:results (status OK, errors)
        W->>R: XACK
    else el código no parsea
        W->>R: XADD tasks:results (status INVALID_SOURCE, errors)
        W->>R: XACK
    else falla el worker (excepción o caída)
        Note over W,R: no hay ACK, la tarea queda pendiente
        R->>W: re-entrega (XPENDING + XCLAIM, intento 2 y 3)
        opt se agotan los 3 intentos (REDIS_MAX_ATTEMPTS)
            W->>R: XADD tasks:results (status FAILED, errorMessage)
            W->>R: XACK
        end
    end

    R->>C: XREADGROUP (tasks:results, con XAUTOCLAIM de lo pendiente)
    C->>DB: actualiza el estado si el contentHash coincide
    Note over C,DB: en lint, OK sin errores = COMPLIANT y OK con errores = NON_COMPLIANT, en format OK = DONE, INVALID_SOURCE o FAILED = FAILED
    UI->>S: GET /api/snippets (polling)
    S-->>UI: estado final (compliant, non-compliant o failed)

    opt tareas colgadas
        S->>R: re-encola las tareas PENDING vencidas
    end
```

El proceso es tolerante a fallos: un snippet que falla tres veces queda en `FAILED` y el resto sigue, así que no se frena el lote. Si el contenido cambió mientras la tarea estaba en vuelo, el `contentHash` no coincide y el resultado se descarta. Si el resultado de `FORMAT` es `OK`, el formateado se guarda como blob en Assets (id derivado) y su `formatted_source_hash` en `snippets-db` (T4, diagrama h).

## (d) Ejecución interactiva por WebSocket

La UI abre un WebSocket contra Snippets, que valida el token y el permiso y abre otro hacia Language. Snippets reenvía los mensajes en ambos sentidos. El intérprete se queda esperando cuando pide un input y cada `println` se manda al instante.

```mermaid
sequenceDiagram
    actor U as Usuario
    participant UI as UI
    participant S as Snippets (relay)
    participant P as Permissions
    participant L as Language

    U->>UI: Run
    UI->>S: WSS /api/snippets/{id}/run?access_token=JWT
    S->>S: valida el JWT
    S->>P: GET /permissions/check?userId&snippetId&action=READ
    alt sin autenticación o sin permiso
        S-->>UI: cierre 1008
    else autorizado
        S->>L: WS /languages/{lang}/run
        S->>L: {type: start, content, version}
        L-->>S: {type: output, value}
        S-->>UI: {type: output, value}
        L-->>S: {type: input-request, prompt}
        S-->>UI: {type: input-request, prompt}
        UI-->>U: muestra el prompt
        U->>UI: escribe el valor
        UI->>S: {type: input, value}
        S->>L: {type: input, value}
        L-->>S: {type: output, value}
        S-->>UI: {type: output, value}
        alt termina bien
            L-->>S: {type: finished}
            S-->>UI: {type: finished}
            S-->>UI: cierre 1000
        else error de sintaxis, de runtime o timeout de input (60 s)
            L-->>S: {type: error, message, line, column}
            S-->>UI: {type: error, message, line, column}
            L-->>S: cierre 1000
            S-->>UI: cierre 1000 (reenvía el código de Language)
        else Language no responde, se cae o vence el idle del relay
            S-->>UI: {type: error, message}
            S-->>UI: cierre 1011
        else el usuario corta
            UI->>S: {type: stop}
            S->>L: {type: stop}
            S-->>UI: cierre 1000
        end
    end
```

Códigos de cierre de Language: 1000 para `finished`, `stop`, errores del programa y timeout de input; 1008 para violaciones del protocolo y si no llega `start` a los 10 s; 1011 para "busy", el límite de 5 minutos y errores internos. El relay reenvía el código de Language, usa 1008 para sus propias fallas de autenticación o permiso, y manda `error` más 1011 si Language no responde, se corta o vence su idle.

## (e) Correr un test (streaming por WebSocket)

El test (inputs y outputs esperados) vive en Snippets. La UI abre un WebSocket contra Snippets, que valida el token y el permiso, abre otro hacia Language (el mismo `/languages/{lang}/run` de la ejecución interactiva) y hace de "usuario" automático: contesta cada `input-request` con el siguiente input del test y reenvía cada `output` a la UI apenas llega. Al terminar compara los outputs en orden y manda un `result`. Si faltan inputs, el test queda `FAILED` con el mensaje "El test no tiene suficientes inputs". El endpoint REST `POST /snippets/{id}/tests/{testId}/run` sigue existiendo (respuesta única, sin streaming).

```mermaid
sequenceDiagram
    actor U as Usuario
    participant UI as UI
    participant S as Snippets
    participant P as Permissions
    participant A as Assets
    participant L as Language

    U->>UI: Run test
    UI->>S: WSS /api/snippets/{id}/tests/{testId}/run?access_token=JWT
    S->>S: valida el JWT
    S->>P: GET /permissions/check?userId&snippetId&action=READ
    alt sin autenticación o sin permiso
        S-->>UI: cierre 1008
    else autorizado
        S->>A: GET /v1/assets/{snippetId}
        A-->>S: contenido
        S->>L: WS /languages/{lang}/run
        S->>L: {type: start, content, version}
        loop mientras el programa corre
            L-->>S: {type: output, value}
            S-->>UI: {type: output, value}
            UI-->>U: muestra el output en vivo
            opt el programa pide un input
                L-->>S: {type: input-request, prompt}
                alt quedan inputs en el test
                    S->>L: {type: input, value} (el siguiente del test)
                else se acabaron los inputs
                    S->>L: {type: stop}
                    Note over S: FAILED, "El test no tiene suficientes inputs"
                end
            end
        end
        L-->>S: {type: finished}
        S->>S: compara actualOutputs con expectedOutputs y guarda lastStatus
        S-->>UI: {type: result, testId, status PASSED o FAILED, expectedOutputs, actualOutputs, error}
        S-->>UI: cierre 1000
        UI-->>U: Pass o Fail
    end
    opt falla de infraestructura (Language no responde, se corta, Assets)
        S-->>UI: {type: error, message}
        S-->>UI: cierre 1011
    end
```

## (f) Revalidación cuando cambia la versión del parser

Language informa la versión de su motor (`engineVersion`) en `GET /languages`. `EngineVersionWatcher` de Snippets la compara con la última guardada al arrancar y cada `ENGINE_CHECK_INTERVAL` (10 minutos por defecto). Si cambió, o el lenguaje se ve por primera vez, encola un `LINT` por snippet por el mismo mecanismo asíncrono del diagrama (c). Un código que ya no parsea termina en `FAILED`. Para demos existe `POST /snippets/revalidate`, que re-encola el lint de los snippets del usuario (202 con `{queued}`).

```mermaid
sequenceDiagram
    participant J as EngineVersionWatcher (Snippets)
    participant L as Language
    participant DB as snippets-db
    participant R as Redis Streams
    participant W as Language workers

    Note over J: al arrancar y cada ENGINE_CHECK_INTERVAL
    J->>L: GET /languages
    L-->>J: [{id, versions, engineVersion}]
    J->>DB: lee la engineVersion guardada
    alt cambió la engineVersion
        J->>DB: marca los snippets del lenguaje en PENDING y guarda la nueva versión
        loop por cada snippet del lenguaje
            J->>R: XADD tasks:printscript (LINT)
        end
        R->>W: tareas
        W->>R: XADD tasks:results
        Note over R,DB: el consumidor actualiza el lint (INVALID_SOURCE queda FAILED, ver diagrama c)
    else igual
        J->>J: no hace nada
    end
```

## (g) Editar un snippet y correr sus tests automáticamente (US16)

Al actualizar el contenido (`PUT /snippets/{id}` o `/upload`), Snippets valida y guarda, deja todos los tests del snippet en `PENDING` dentro de la misma transacción y responde sin esperar. Después del commit, un listener asíncrono corre cada test contra Language y actualiza su `lastStatus`. Es tolerante a fallos: si un test falla por infraestructura o por inputs insuficientes, queda `FAILED` y se sigue con el resto. La UI ve `PENDING` y luego `PASSED` o `FAILED` consultando `GET /snippets/{id}/tests`.

```mermaid
sequenceDiagram
    actor U as Usuario
    participant UI as UI
    participant S as Snippets
    participant DB as snippets-db
    participant W as Ejecutor async (Snippets, tras el commit)
    participant L as Language

    U->>UI: guarda el snippet editado
    UI->>S: PUT /api/snippets/{id} (JWT)
    S->>S: permiso de escritura, valida con Language y lintea
    S->>DB: guarda el contenido y marca los tests en PENDING
    S-->>UI: 200 con el snippet (no espera a los tests)
    Note over S,W: AFTER_COMMIT: se dispara la ejecución asíncrona
    S-)W: tests del snippet
    loop por cada test, uno a la vez
        W->>L: WS /languages/{lang}/run (inputs del test)
        alt corre bien
            L-->>W: outputs y finished
            W->>DB: lastStatus = PASSED o FAILED (según la comparación)
        else falla la ejecución o faltan inputs
            W->>DB: lastStatus = FAILED con el error
        end
    end
    UI->>S: GET /api/snippets/{id}/tests (polling)
    S-->>UI: lastStatus PENDING
    UI->>S: GET /api/snippets/{id}/tests
    S-->>UI: lastStatus PASSED o FAILED
```

El resultado de los tests no modifica ni revierte el update: si un test falla, el contenido nuevo igual queda guardado.

## (h) Descargar el original o el formateado (US13)

`GET /snippets/{id}/download` (con `?formatted=true` para la versión formateada) exige permiso `READ`. El original sale tal cual de Assets. El formateado es un segundo blob en Assets, bajo el UUID derivado `UUID.nameUUIDFromBytes("formatted:" + snippetId)` (lo deja el flujo asíncrono del diagrama c). `DownloadService` lo usa solo si `format_status` es `DONE` y `formatted_source_hash` coincide con la guardia actual, `sha256(lenguaje + versión + hash del contenido)`. Si el estado es `PENDING` (cambiaron las reglas) o `FAILED`, si la guardia no coincide, si el blob no existe o si Assets da error, formatea al vuelo con las reglas `FORMAT` actuales del **owner** del snippet, no las de quien descarga. El nombre del archivo es `<nombre>.<extensión del lenguaje>` y la respuesta va con `Content-Disposition: attachment`.

```mermaid
sequenceDiagram
    actor U as Usuario
    participant UI as UI
    participant S as Snippets
    participant P as Permissions
    participant DB as snippets-db
    participant A as Assets
    participant L as Language

    U->>UI: Descargar (original o formateado)
    UI->>S: GET /api/snippets/{id}/download[?formatted=true] (JWT)
    S->>P: GET /permissions/check?userId&snippetId&action=READ
    alt sin permiso
        P-->>S: denegado
        S-->>UI: 403 o 404
    else autorizado
        S->>DB: lee la metadata del snippet
        alt formatted=false
            S->>A: GET /v1/assets/{snippetId}
            A-->>S: contenido original
        else formatted=true
            DB-->>S: metadata (incluidos format_status y formatted_source_hash)
            S->>A: GET /v1/assets/{snippetId}
            A-->>S: contenido original
            alt format_status = DONE y la guardia coincide
                S->>A: GET /v1/assets/{id derivado de "formatted:"+snippetId}
                A-->>S: contenido formateado
            else PENDING, FAILED, guardia distinta, blob ausente o error de Assets
                S->>DB: reglas FORMAT del owner
                S->>L: POST /languages/{lang}/format {content, version, reglas del owner}
                L-->>S: contenido formateado
            end
        end
        S-->>UI: 200 archivo adjunto (Content-Disposition)
        UI-->>U: guarda el archivo
    end
```

El original nunca se modifica: original y formateado son blobs separados en Assets y `snippets-db` solo guarda `formatted_source_hash` (T4). Con `SNIPPET_STORAGE=database` el formateado queda en `formatted_content`.
