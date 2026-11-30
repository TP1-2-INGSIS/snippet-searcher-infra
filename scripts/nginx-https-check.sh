#!/usr/bin/env bash
# Valida la configuracion HTTPS de nginx tal como la arma el proxy del stack (nginx/entrypoint.sh
# + render-conf.sh + ssl.conf.template + security-headers.conf.template) sin VM ni Let's Encrypt:
# certificado autofirmado, un nginx falso como `ui` y `snippet-service`, y curl.
# Chequea nginx -t, los headers de seguridad en cada location (incluida la pagina de error y /api/),
# CSP_MODE, el redirect HTTP -> HTTPS y el desafio ACME. Corre en CI (job nginx-https de e2e.yml).
# Requiere docker, openssl y curl.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE="${NGINX_IMAGE:-nginx:1.27-alpine}"
DOMAIN=snippets.test
AUTH0=tenant.example.auth0.com
HTTPS_PORT="${HTTPS_PORT:-18443}"
HTTP_PORT="${HTTP_PORT:-18081}"
RUN_ID="nginx-check-$$"
NET="$RUN_ID-net"
UP="$RUN_ID-upstream"
PROXY="$RUN_ID-proxy"
WORK="$(mktemp -d)"
FAILS=0

cleanup() {
  docker rm -f "$PROXY" "$UP" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; FAILS=$((FAILS + 1)); }
ok() { echo "OK: $*"; }

# --- Fixtures: certificado en el layout de Let's Encrypt, desafio ACME y upstream falso ----------
mkdir -p "$WORK/le/live/$DOMAIN" "$WORK/www/.well-known/acme-challenge"
openssl req -x509 -nodes -newkey rsa:2048 -days 1 -subj "/CN=$DOMAIN" \
  -keyout "$WORK/le/live/$DOMAIN/privkey.pem" \
  -out "$WORK/le/live/$DOMAIN/fullchain.pem" >/dev/null 2>&1
echo "acme-ok" > "$WORK/www/.well-known/acme-challenge/check-token"
# Upstream en 8080 (snippet-service): 200 JSON con un X-Frame-Options propio (como Spring Security,
# que nginx debe ocultar) y /down cierra la conexion sin responder (nginx genera el 502).
# En 80 (ui) queda la pagina de bienvenida de la imagen.
cat > "$WORK/upstream.conf" <<'CONF'
server {
    listen 8080;
    location = /down { return 444; }
    location / {
        add_header X-Frame-Options SAMEORIGIN;
        default_type application/json;
        return 200 '{"ok":true}';
    }
}
CONF
chmod -R a+rX "$WORK"

docker network create "$NET" >/dev/null
docker run -d --name "$UP" --network "$NET" --network-alias ui --network-alias snippet-service \
  -v "$WORK/upstream.conf:/etc/nginx/conf.d/upstream.conf:ro" "$IMAGE" >/dev/null

# start_proxy <CSP_MODE> <AUTH0_DOMAIN>: arranca el proxy con el mismo entrypoint que el stack.
start_proxy() {
  docker rm -f "$PROXY" >/dev/null 2>&1 || true
  docker run -d --name "$PROXY" --network "$NET" \
    -e DOMAIN="$DOMAIN" -e CSP_MODE="$1" -e AUTH0_DOMAIN="$2" \
    -v "$REPO_DIR/nginx:/nginx-src:ro" \
    -v "$REPO_DIR/nginx/errors:/usr/share/nginx/html/errors:ro" \
    -v "$WORK/le:/etc/letsencrypt:ro" \
    -v "$WORK/www:/var/www/certbot:ro" \
    -p "127.0.0.1:$HTTPS_PORT:443" -p "127.0.0.1:$HTTP_PORT:80" \
    --entrypoint /bin/sh "$IMAGE" /nginx-src/entrypoint.sh >/dev/null
  for _ in $(seq 1 30); do
    if curl -sk -o /dev/null --resolve "$DOMAIN:$HTTPS_PORT:127.0.0.1" "https://$DOMAIN:$HTTPS_PORT/"; then
      if docker exec "$PROXY" nginx -t -q; then ok "nginx -t (CSP_MODE=$1, AUTH0_DOMAIN=${2:-vacio})"; else fail "nginx -t"; fi
      return 0
    fi
    sleep 1
  done
  docker logs "$PROXY" >&2 || true
  echo "FAIL: el proxy no respondio por HTTPS" >&2
  exit 1
}

# fetch <https|http> <path>: headers de la respuesta (sin CR), sin seguir redirects.
fetch() {
  if [ "$1" = https ]; then
    curl -sk -D - -o /dev/null --resolve "$DOMAIN:$HTTPS_PORT:127.0.0.1" "https://$DOMAIN:$HTTPS_PORT$2" | tr -d '\r'
  else
    curl -s -D - -o /dev/null --resolve "$DOMAIN:$HTTP_PORT:127.0.0.1" "http://$DOMAIN:$HTTP_PORT$2" | tr -d '\r'
  fi
}
status_of() { head -n1 <<<"$1" | awk '{print $2}'; }
expect_line() { # <label> <headers> <regex de linea completa, sin distinguir mayusculas>
  if grep -qiE "^$3\$" <<<"$2"; then ok "$1: $3"; else fail "$1: falta '$3'"; fi
}
expect_count() { # <label> <headers> <header> <n>
  local n
  n="$(grep -ciE "^$3:" <<<"$2" || true)"
  if [ "$n" -eq "$4" ]; then ok "$1: $3 x$4"; else fail "$1: $3 aparece $n veces (esperado $4)"; fi
}

# check_security <label> <headers> <header CSP esperado> [<origen auth0 esperado>]
check_security() {
  local label="$1" h="$2" csp="$3" auth0="${4:-}" other
  expect_line "$label" "$h" "strict-transport-security: max-age=31536000; includeSubDomains"
  expect_line "$label" "$h" "x-content-type-options: nosniff"
  expect_line "$label" "$h" "x-frame-options: DENY"
  expect_count "$label" "$h" "x-frame-options" 1
  expect_count "$label" "$h" "x-content-type-options" 1
  expect_line "$label" "$h" "referrer-policy: strict-origin-when-cross-origin"
  expect_line "$label" "$h" "permissions-policy: .*camera=\(\).*microphone=\(\).*"
  expect_line "$label" "$h" "server: nginx"
  expect_line "$label" "$h" "$csp: default-src 'self'; script-src 'self'; .*connect-src 'self' wss://$DOMAIN ?$auth0; frame-src ?$auth0; object-src 'none'; .*frame-ancestors 'none'; upgrade-insecure-requests"
  if [ "$csp" = "content-security-policy" ]; then other="content-security-policy-report-only"; else other="content-security-policy"; fi
  expect_count "$label" "$h" "$other" 0
}

# --- 1. Modo por defecto (report-only) con Auth0 ---------------------------------------------------
start_proxy report-only "https://$AUTH0/"
CSP=content-security-policy-report-only

H="$(fetch https /)"
[ "$(status_of "$H")" = 200 ] && ok "GET / -> 200" || fail "GET / -> $(status_of "$H")"
check_security "location /" "$H" "$CSP" "https://$AUTH0"

H="$(fetch https /api/ping)"
[ "$(status_of "$H")" = 200 ] && ok "GET /api/ping -> 200" || fail "GET /api/ping -> $(status_of "$H")"
check_security "location /api/" "$H" "$CSP" "https://$AUTH0"
expect_line "location /api/" "$H" "x-request-id: [A-Za-z0-9._-]{8,64}"

H="$(fetch https /api/down)"
[ "$(status_of "$H")" = 502 ] && ok "GET /api/down -> 502 (pagina de error)" || fail "GET /api/down -> $(status_of "$H")"
check_security "error_page 502" "$H" "$CSP" "https://$AUTH0"

H="$(fetch http '/algo?x=1')"
[ "$(status_of "$H")" = 301 ] && ok "HTTP -> 301" || fail "HTTP /algo -> $(status_of "$H")"
expect_line "redirect HTTP" "$H" "location: https://$DOMAIN/algo\\?x=1"
expect_count "redirect HTTP" "$H" "strict-transport-security" 0
expect_line "redirect HTTP" "$H" "server: nginx"

BODY="$(curl -s --resolve "$DOMAIN:$HTTP_PORT:127.0.0.1" "http://$DOMAIN:$HTTP_PORT/.well-known/acme-challenge/check-token")"
[ "$BODY" = "acme-ok" ] && ok "desafio ACME por HTTP" || fail "desafio ACME: '$BODY'"

# Healthcheck del proxy (el de docker-stack.yml): responde desde 127.0.0.1 y se niega desde afuera.
if docker exec "$PROXY" wget -q --spider http://127.0.0.1/nginx-health; then ok "healthcheck /nginx-health desde el contenedor"; else fail "healthcheck /nginx-health"; fi
H="$(fetch http /nginx-health)"
[ "$(status_of "$H")" = 403 ] && ok "/nginx-health desde afuera -> 403" || fail "/nginx-health desde afuera -> $(status_of "$H")"

# --- 2. CSP_MODE=enforce -----------------------------------------------------------------------------
start_proxy enforce "$AUTH0"
check_security "enforce" "$(fetch https /)" "content-security-policy" "https://$AUTH0"

# --- 3. enforce sin AUTH0_DOMAIN: se degrada a report-only --------------------------------------------
start_proxy enforce ""
check_security "sin Auth0" "$(fetch https /)" "content-security-policy-report-only" ""

if [ "$FAILS" -gt 0 ]; then
  echo "nginx HTTPS: $FAILS chequeos fallaron" >&2
  docker logs "$PROXY" >&2 || true
  exit 1
fi
echo "nginx HTTPS: todos los chequeos pasaron"
