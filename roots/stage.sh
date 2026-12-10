#!/usr/bin/env bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."

db=glorieta-postgres
network=glorieta-private
base=/opt/glorieta
state=$(mktemp -d "$base/staging.XXXXXX")
origin=http://127.0.0.1:17881

for name in glorieta-web glorieta-rest; do
  if docker container inspect "$name" >/dev/null 2>&1; then
    echo "ERROR: el contenedor $name ya existe."
    exit 1
  fi
done
if docker network inspect "$network" >/dev/null 2>&1; then
  echo "ERROR: la red $network ya existe."
  exit 1
fi
backup=$(find "$base/backups" -mindepth 2 -maxdepth 2 -path '*/glorieta-photos-*/manifest.json' -print | sort | tail -1)
test -n "$backup"
test "$(find "$(dirname "$backup")/objects" -type f | wc -l)" -eq 152
docker build -t glorieta-roots:staging -f roots/Dockerfile .
docker pull postgrest/postgrest:v12.2.12
openssl rand -hex 32 > "$state/photo-signing-key"
cp -a "$(dirname "$backup")/objects" "$state/photos"

rest_password=$(openssl rand -hex 32)
printf 'PGRST_DB_URI=postgresql://glorieta_http:%s@%s:5432/glorieta\n' "$rest_password" "$db" > "$state/rest.env"
cat >> "$state/rest.env" <<'CONFIG'
PGRST_DB_ANON_ROLE=glorieta_http
PGRST_DB_SCHEMAS=public
CONFIG
{
  printf "CREATE ROLE glorieta_http LOGIN PASSWORD '%s';\n" "$rest_password"
  cat <<'SQL'
GRANT CONNECT ON DATABASE glorieta TO glorieta_http;
GRANT USAGE ON SCHEMA public, extensions TO glorieta_http;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.glorieta_products, public.glorieta_movements,
  public.glorieta_pedidos, public.glorieta_remitos, public.glorieta_staff_sessions TO glorieta_http;
GRANT SELECT ON public.glorieta_staff TO glorieta_http;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO glorieta_http;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO glorieta_http;
CREATE POLICY glorieta_local_service ON public.glorieta_products TO glorieta_http USING (true) WITH CHECK (true);
CREATE POLICY glorieta_local_service ON public.glorieta_movements TO glorieta_http USING (true) WITH CHECK (true);
CREATE POLICY glorieta_local_service ON public.glorieta_pedidos TO glorieta_http USING (true) WITH CHECK (true);
CREATE POLICY glorieta_local_service ON public.glorieta_remitos TO glorieta_http USING (true) WITH CHECK (true);
CREATE POLICY glorieta_local_service ON public.glorieta_staff_sessions TO glorieta_http USING (true) WITH CHECK (true);
CREATE POLICY glorieta_local_service ON public.glorieta_staff FOR SELECT TO glorieta_http USING (true);
SQL
} | docker exec -i "$db" psql -Xq --single-transaction -v ON_ERROR_STOP=1 -U postgres -d glorieta
unset rest_password

docker network create --internal "$network" >/dev/null
docker network connect "$network" "$db"
docker run -d --name glorieta-rest --network "$network" --restart unless-stopped \
  --env-file "$state/rest.env" postgrest/postgrest:v12.2.12 >/dev/null

# Publish the web port only on host loopback for SSH-tunnel testing.
docker network create glorieta-test-web >/dev/null
docker run -d --name glorieta-web --network glorieta-test-web --restart unless-stopped \
  -p 127.0.0.1:17881:8080 -e "GLORIETA_ORIGIN=$origin" \
  --user 0:0 --cap-drop ALL --security-opt no-new-privileges:true \
  --mount "type=bind,source=$state/photos,target=/photos" \
  --mount "type=bind,source=$state/photo-signing-key,target=/run/photo-signing-key,readonly" \
  glorieta-roots:staging >/dev/null
docker network connect "$network" glorieta-web

curl -fsS --retry 12 --retry-delay 2 --retry-all-errors --max-time 5 \
  "$origin/functions/v1/glorieta-monitor" > "$state/monitor.json"
curl -fsS "$origin/" >/dev/null
curl -fsS "$origin/monitor.html" >/dev/null
python3 - "$origin" "$state/monitor.json" <<'PY'
import json
import sys
from urllib.request import urlopen
from concurrent.futures import ThreadPoolExecutor

origin, manifest = sys.argv[1:]
with open(manifest) as file:
    products = json.load(file)["products"]
assert products, "Monitor no devolvió productos."
photos = {product["photo_url"] for product in products if product.get("photo_url")}
assert photos, "Monitor no devolvió enlaces de fotos."
def check(path):
    assert path.startswith("/photos?")
    with urlopen(origin + path, timeout=10) as response:
        assert response.headers.get("Content-Type") == "image/jpeg"
        assert response.read(2) == b"\xff\xd8"
with ThreadPoolExecutor(max_workers=8) as pool:
    list(pool.map(check, photos))
print(f"GLORIETA PRUEBA LOCAL OK: {len(products)} productos activos y {len(photos)} fotos visibles")
PY
