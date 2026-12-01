# User stories y cómo las cubre el sistema

Fuente: "Snippet Searcher - Casos de uso" (US1 a US16). Las rutas son las de Snippets, que es la única puerta de la UI (nginx las expone bajo `/api`).

| US | Título | Cómo la cubre el sistema |
|---|---|---|
| 1 | Crear snippet mediante archivo | Snippets `POST /snippets/upload`. La `description` es obligatoria (no vacía; si falta, 400). Valida con Language (`/languages/{lang}/validate`); si es inválido responde 422 con `{rule, message, line, column}`. Lintea y guarda el snippet y registra al owner en Permissions. El contenido se guarda en Assets (`SNIPPET_STORAGE=assets`), con compensación si algo falla. Ver [secuencia (a)](secuencias.md#a-crear-un-snippet-con-validación). |
| 2 | Actualizar snippet mediante archivo | Snippets `PUT /snippets/{id}/upload`, con la misma validación y el mismo 422. La `description` es opcional, pero si se envía no puede ser vacía. Dispara el testing automático (US16). Permiso de escritura consultado a Permissions. |
| 3 | Crear snippet en editor | Snippets `POST /snippets`, mismas reglas que la US1 (incluida la `description` obligatoria). |
| 4 | Actualizar snippet en editor | Snippets `PUT /snippets/{id}`, mismas reglas que la US2 (`description` opcional pero no vacía si se envía). Dispara la US16. |
| 5 | Visualizar todos los snippets | Snippets `GET /snippets` con filtros por relación (autor, compartido o ambos), nombre, lenguaje y validez, y orden por esos campos. Muestra el estado de lint, con `pending` mientras corren las tareas asíncronas. |
| 6 | Visualizar un snippet | Snippets `GET /snippets/{id}` (datos, contenido y reglas incumplidas) y `GET /snippets/{id}/tests` (cada test expone `lastStatus`: `NOT_RUN`, `PENDING`, `PASSED` o `FAILED`). |
| 7 | Compartir snippet | Snippets `GET /users` (proxy a Permissions, que busca en la Management API de Auth0) y `POST /snippets/{id}/share` (rol `READ` sobre el snippet y sus tests; un duplicado da 409). Ver [secuencia (b)](secuencias.md#b-compartir-con-búsqueda-de-usuarios-de-auth0). |
| 8 | Crear tests | Snippets `POST /snippets/{id}/tests`, `GET`, `PUT` y `DELETE /snippets/{id}/tests/{testId}`. Inputs y outputs ordenados; se aceptan tests que no pasan. |
| 9 | Correr tests | WebSocket `wss://<host>/api/snippets/{id}/tests/{testId}/run?access_token=<jwt>`: Snippets abre un WebSocket a Language `/languages/{lang}/run`, contesta cada `input-request` con el siguiente input del test, reenvía cada `output` en vivo y cierra con `{type: result, status: PASSED\|FAILED, expectedOutputs, actualOutputs, error}` (errores de infraestructura: `{type: error}`; sin inputs suficientes: `FAILED`). El REST `POST /snippets/{id}/tests/{testId}/run` sigue disponible. Se corre uno a la vez. Ver [secuencia (e)](secuencias.md#e-correr-un-test). |
| 10 | Ejecución interactiva | WebSocket `wss://<host>/api/snippets/{id}/run`, con relay de Snippets hacia Language `/languages/{lang}/run`. Mensajes `input-request`, `input`, `output`, `finished` y `error`. Ver [secuencia (d)](secuencias.md#d-ejecución-interactiva-por-websocket). |
| 11 | Habilitar reglas de formateo | Snippets `GET` y `PUT /rules/{language}/format`. Reglas por defecto de PrintScript; se habilitan y deshabilitan. |
| 12 | Formateo automático | `PUT /rules/{language}/format` responde 202 y encola una tarea `FORMAT` por snippet en Redis Streams; los workers de Language procesan. Tolerante a fallos: reintentos y salto del snippet que falla (`FAILED`). El formateo **pisa el contenido original** en Assets (una sola copia; si el formateado es igual no se escribe nada) y Snippets re-encola un `LINT` del snippet. `SnippetDetail` expone `formatStatus` (`PENDING`/`DONE`/`FAILED`) y la UI re-consulta mientras está `PENDING`. Ver [secuencia (c)](secuencias.md#c-aplicar-reglas-de-forma-asíncrona-lint-y-formato) y T4. |
| 13 | Descarga | Snippets `GET /snippets/{id}/download[?formatted=true]`. El original sale del blob de Assets; la versión formateada se formatea al vuelo con las reglas `FORMAT` del owner. Tras un formateo automático el original ya está formateado, así que ambas descargas coinciden (limitación aceptada de la nota de US13, ver T4). Ver [secuencia (h)](secuencias.md#h-descargar-el-original-o-el-formateado-us13). |
| 14 | Habilitar reglas de linting | Snippets `GET` y `PUT /rules/{language}/lint`, con las reglas por defecto de PrintScript. |
| 15 | Linting automático | `PUT /rules/{language}/lint` responde 202 y encola tareas `LINT`; mismo mecanismo y tolerancia a fallos que la US12. |
| 16 | Testing automático | Al editar el contenido, Snippets deja todos los tests en `PENDING` y los corre de forma asíncrona después del commit (el PUT no espera). Tolerante a fallos: un test que falla no frena al resto. `GET /snippets/{id}/tests` muestra `lastStatus` (`PENDING`, luego `PASSED` o `FAILED`); el resultado no modifica el update. Ver [secuencia (g)](secuencias.md#g-editar-un-snippet-y-correr-sus-tests-automáticamente-us16). |

## Requisitos transversales de la consigna

| Requisito | Cómo se cumple |
|---|---|
| Usuarios autenticados | Auth0 (login en la UI) y validación del JWT en Snippets. |
| Re-evaluar todos los snippets con cada versión nueva del parser | Comparación de `engineVersion` y re-encolado. `EngineVersionWatcher` al arrancar y cada `ENGINE_CHECK_INTERVAL`, más `POST /snippets/revalidate`. Ver [secuencia (f)](secuencias.md#f-revalidación-cuando-cambia-la-versión-del-parser). |
| Otros lenguajes en el futuro | Language expone `/languages/{lang}/...` y `GET /languages`; Snippets no conoce el motor. |
