#!/bin/sh
# Genera /etc/nginx/conf.d/default.conf segun el estado de los certificados.
#  - Si existe el certificado de $DOMAIN: plantilla HTTPS (ssl.conf.template) y los headers de
#    seguridad (security-headers.conf.template -> /etc/nginx/security-headers.conf).
#  - Si no: configuracion HTTP (default.conf), necesaria para el desafio ACME inicial.
# Requiere DOMAIN en el entorno. Opcionales: AUTH0_DOMAIN (origen de Auth0 en la CSP) y
# CSP_MODE (report-only por defecto | enforce).
set -e
SRC=/nginx-src/conf.d
OUT=/etc/nginx/conf.d/default.conf
HEADERS_OUT=/etc/nginx/security-headers.conf

if [ -n "$DOMAIN" ] && [ -f "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" ]; then
  # Origen de Auth0 para connect-src/frame-src: se acepta con o sin https:// y barra final, y se
  # valida como hostname (el valor termina dentro de un header de nginx).
  auth0_host=$(printf '%s' "${AUTH0_DOMAIN:-}" | sed -e 's#^[Hh][Tt][Tt][Pp][Ss]*://##' -e 's#/*$##')
  case "$auth0_host" in
    "" | *[!A-Za-z0-9.-]*) auth0_host="" ;;
  esac

  case "${CSP_MODE:-report-only}" in
    enforce) CSP_HEADER="Content-Security-Policy" ;;
    report-only) CSP_HEADER="Content-Security-Policy-Report-Only" ;;
    *)
      echo "render-conf: CSP_MODE='$CSP_MODE' invalido (enforce|report-only); se usa report-only" >&2
      CSP_HEADER="Content-Security-Policy-Report-Only"
      ;;
  esac

  if [ -n "$auth0_host" ]; then
    AUTH0_ORIGIN="https://$auth0_host"
  else
    # Sin Auth0 la CSP romperia el login: se degrada a report-only en vez de bloquear.
    echo "render-conf: AUTH0_DOMAIN vacio o invalido; la CSP queda en report-only sin origen de Auth0" >&2
    AUTH0_ORIGIN=""
    CSP_HEADER="Content-Security-Policy-Report-Only"
  fi
  export AUTH0_ORIGIN CSP_HEADER

  envsubst '${DOMAIN} ${AUTH0_ORIGIN} ${CSP_HEADER}' < "$SRC/security-headers.conf.template" > "$HEADERS_OUT"
  envsubst '${DOMAIN}' < "$SRC/ssl.conf.template" > "$OUT"
  echo "render-conf: HTTPS activo para $DOMAIN ($CSP_HEADER, Auth0: ${AUTH0_ORIGIN:-ninguno})"
else
  cp "$SRC/default.conf" "$OUT"
  echo "render-conf: sin certificado para '$DOMAIN', usando HTTP"
fi
