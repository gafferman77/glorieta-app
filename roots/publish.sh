#!/usr/bin/env bash
set -euo pipefail
umask 077

domain=glorieta.portalroots.com
origin=https://$domain
proxy=coolify-proxy
network=glorieta-ingress
web=glorieta-production
directory=/data/coolify/proxy/dynamic
config="$directory/glorieta-roots.yaml"

test -d "$directory"
test "$(docker inspect --format '{{.State.Running}}' "$proxy")" = true
test "$(docker inspect --format '{{.State.Running}}' glorieta-rest)" = true
image=$(docker inspect --format '{{.Image}}' glorieta-web)
candidate=$(mktemp /opt/glorieta/route.XXXXXX)
trap 'rm -f "$candidate"' EXIT
cat > "$candidate" <<'YAML'
http:
  routers:
    glorieta-roots-http:
      entryPoints: [http]
      rule: "Host(`glorieta.portalroots.com`)"
      middlewares: [glorieta-roots-https]
      service: glorieta-roots
    glorieta-roots-https:
      entryPoints: [https]
      rule: "Host(`glorieta.portalroots.com`)"
      service: glorieta-roots
      tls:
        certResolver: letsencrypt
  middlewares:
    glorieta-roots-https:
      redirectScheme:
        scheme: https
        permanent: true
  services:
    glorieta-roots:
      loadBalancer:
        servers:
          - url: "http://glorieta-production:8080"
YAML
if [ -e "$config" ] && ! cmp -s "$candidate" "$config"; then
  echo "ERROR: ya existe una configuración diferente para Glorieta."
  exit 1
fi
if ! docker network inspect "$network" >/dev/null 2>&1; then
  docker network create "$network" >/dev/null
fi
attach() {
  local target=$1 target_network=$2
  if ! docker inspect --format '{{range $name, $value := .NetworkSettings.Networks}}{{println $name}}{{end}}' "$target" |
       grep -Fxq "$target_network"; then
    docker network connect "$target_network" "$target"
  fi
}
if ! docker container inspect "$web" >/dev/null 2>&1; then
  docker run -d --name "$web" --restart unless-stopped --network "$network" \
    -e "GLORIETA_ORIGIN=$origin" --volumes-from glorieta-web \
    --user 0:0 --cap-drop ALL --security-opt no-new-privileges:true "$image" >/dev/null
fi
attach "$web" glorieta-private
attach "$proxy" "$network"
if [ ! -e "$config" ]; then
  pending=$(mktemp "$directory/.glorieta.XXXXXX")
  install -m 644 "$candidate" "$pending"
  mv -T "$pending" "$config"
fi

echo "Ruta de Glorieta activada. Verificando HTTPS..."
curl --noproxy '*' --resolve "$domain:443:127.0.0.1" -fsS \
  --retry 12 --retry-delay 4 --retry-all-errors --max-time 5 -o /dev/null "$origin/"
curl --noproxy '*' --resolve "$domain:443:127.0.0.1" -fsS -o /dev/null "$origin/monitor.html"
count=$(curl --noproxy '*' --resolve "$domain:443:127.0.0.1" -fsS "$origin/functions/v1/glorieta-monitor" |
  python3 -c 'import json,sys; p=json.load(sys.stdin)["products"]; assert p; print(len(p))')
status=$(curl --noproxy '*' --resolve "$domain:443:127.0.0.1" -sS -o /dev/null -w '%{http_code}' \
  -H "Origin: $origin" -H 'Content-Type: application/json' -d '{"action":"list"}' \
  "$origin/functions/v1/glorieta-api")
test "$status" = 401
printf 'GLORIETA HTTPS OK | %s productos activos | acceso protegido\n' "$count"
