#!/bin/bash
# Runs the external repository's real MCP handler, not a replica. Requires the
# local checkout with its JS dependencies and a locally available Docker image.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
src="$(cd "${GOLOS_CONSTANCE_SRC:?Set GOLOS_CONSTANCE_SRC to the local Constance checkout}" && pwd)"
test -x "$src/node_modules/.bin/tsx"
test -r "$src/app/api/mcp/[transport]/route.ts"
dir="$(mktemp -d)"
container=""
server=""
cleanup() {
  if [[ -n "$server" ]]; then kill "$server" 2>/dev/null || true; wait "$server" 2>/dev/null || true; fi
  if [[ -n "$container" ]]; then docker stop -t 1 "$container" >/dev/null || true; fi
  rm -f "$dir/port" "$dir/server.log" "$dir/test.log"
  rmdir "$dir" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT TERM
password="$(openssl rand -hex 24)"
key="fixture-$(openssl rand -hex 24)"
container="$(docker run --pull=never --rm -d --label golos.synthetic=constance \
  -e POSTGRES_DB=golos_fixture -e POSTGRES_PASSWORD="$password" \
  --tmpfs /var/lib/postgresql/data:rw,size=384m -p 127.0.0.1::5432 postgres:17-alpine)"
port="$(docker port "$container" 5432/tcp | awk -F: '/^127.0.0.1:/{print $2}')"
[[ "$port" =~ ^[0-9]+$ ]]
for attempt in {1..80}; do
  if docker exec "$container" pg_isready -h 127.0.0.1 -U postgres -d golos_fixture >/dev/null; then break; fi
  sleep 0.25
done
{
  for migration in "$src"/drizzle/000{0,1,7}_*.sql; do cat "$migration"; printf '\n'; done
  cat <<'SQL'
INSERT INTO columns (title,position,environment_id)
  SELECT title, pos, '00000000-0000-0000-0000-000000000001'::uuid FROM
   (VALUES ('Очередь',0), ('Идёт',1), ('Завершено',2)) v(title,pos);
INSERT INTO tasks(title,column_id,position,start_date,completed_at)
  SELECT 'Давняя проверка',id,0,'2024-02-03','2024-02-04' FROM columns WHERE position=2;
INSERT INTO environments (name,color,position) VALUES ('Основная','#777777',1);
SQL
} | docker exec -i "$container" psql -v ON_ERROR_STOP=1 -q -U postgres -d golos_fixture
env -i PATH="$PATH" HOME="$dir" NODE_ENV=test \
  AGENT_API_KEY="$key" DATABASE_URL="postgresql://postgres:$password@127.0.0.1:$port/golos_fixture" \
  "$src/node_modules/.bin/tsx" --tsconfig "$src/tsconfig.json" "$root/Scripts/constance-test-host.cjs" \
  "$src" "$dir/port" >"$dir/server.log" 2>&1 &
server="$!"
for attempt in {1..100}; do
  if [[ -s "$dir/port" ]]; then break; fi
  kill -0 "$server" 2>/dev/null || break
  sleep 0.15
done
if [[ ! -s "$dir/port" ]]; then head -c 1500 "$dir/server.log"; exit 1; fi
service="$(cat "$dir/port")"
[[ "$service" =~ ^[0-9]+$ ]]
echo "Constance $(git -C "$src" rev-parse --short HEAD), isolated PostgreSQL 17"
GOLOS_TEST_CONSTANCE_PORT="$service" GOLOS_TEST_CONSTANCE_KEY="$key" \
  python3 Scripts/test-modules.py --package-path Modules --filter ConstanceIntegrationTests 2>&1 | tee "$dir/test.log"
grep -Eq "ConstanceIntegrationTests testRealBoardRoundTrip.*passed" "$dir/test.log"
[[ "$(cat "$dir/port.dropped")" == after-create ]]
echo "Constance · разрыв сокета после записи, восстановление и сверка без повторного создания проверены"
rm -f "$dir/test.log"
