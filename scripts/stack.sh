#!/usr/bin/env bash
# stack บนเครื่องนี้ (compose.stack.yaml): api 2 ตัว + lb-api, web 2 ตัว + lb-web (+ Cloudflare Tunnel)
# ใช้ PostgreSQL / PgBouncer / MongoDB ที่เตรียมไว้แล้วใน network an22-pg-net (docs/db-init.md) — ไม่ลบ ไม่ล้างข้อมูล
#
#   scripts/stack.sh up [--build] [--public]   เปิด stack — ถ้ารันอยู่แล้ว: สร้างใหม่ทีละตัว (api1 → api2 → web1 → web2) ไม่ล่ม
#   scripts/stack.sh down                      หยุด + ลบ container ของ stack (DB / PgBouncer / MongoDB ยังอยู่)
#   scripts/stack.sh status                    สถานะ + เช็คทุกตัว
#   scripts/stack.sh logs [service…]           ตาม log (เช่น logs api1 api2)
#     --build    build image ใหม่ก่อน: an22-api:local, หน้าบ้าน (npm run build) + an22-web:latest (npm run docker:build)
#     --public   เปิดออกเน็ตด้วย (cloudflared) — ต้องมี TUNNEL_TOKEN, STACK_BASE_URL=https://…, COOKIE_SECURE=true
#                (tunnel ที่รันอยู่แล้วถูกสร้างใหม่ต่อเองแม้ไม่ใส่ --public; ปิดเฉพาะ tunnel: docker compose -f compose.stack.yaml stop tunnel)
#
# env (หรือ .env ที่ root ของ repo — ค่าที่ตั้งใน env แล้วไม่ถูกทับ):
#   DB_APP_PASSWORD, DB_PLATFORM_PASSWORD, PII_KEYS, PII_HASH_KEY, JWT_SECRET, SESSION_SECRET (บังคับ)
#   STACK_BASE_URL (http://localhost:14000), COOKIE_SECURE (false), TUNNEL_TOKEN (--public), WEB_PORT (14000)
#   STACK_NETWORK (an22-pg-net), STACK_DB (an22-pg), STACK_PGBOUNCER (an22-pgbouncer), STACK_MONGO (an22-mongo)
#   FRONTEND_DIR (../FrontEnd-An22), WEB_DIR (../an22-web)
# ห้ามรันพร้อม scripts/local-stack.sh up (ใช้ port 14000 เดียวกัน)
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cmd=up
build=false
public=false
services=()
for arg in "$@"; do
  case "$arg" in
    up | down | status | logs) cmd=$arg ;;
    --build) build=true ;;
    --public) public=true ;;
    -h | --help) sed -n '2,18p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "ไม่รู้จัก: $arg (ใช้ up / down / status / logs / --build / --public)" >&2; exit 2 ;;
    *)
      if [[ $cmd == logs ]]; then services+=("$arg"); else
        echo "ไม่รู้จัก: $arg (ใช้ up / down / status / logs / --build / --public)" >&2; exit 2
      fi
      ;;
  esac
done

# อ่าน .env โดยไม่ทับค่าที่ตั้งไว้แล้ว (ไม่ eval — ค่าอาจมีอักขระพิเศษ); compose อ่าน .env เองอีกชั้น
if [[ -f "$repo/.env" ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || continue
    key="${line%%=*}"
    [[ -n "${!key+x}" ]] || export "$key=${line#*=}"
  done < "$repo/.env"
fi

network=${STACK_NETWORK:-an22-pg-net}
db_host=${STACK_DB:-an22-pg}
pgb_host=${STACK_PGBOUNCER:-an22-pgbouncer}
mongo_host=${STACK_MONGO:-an22-mongo}
mongo_volume=${STACK_MONGO_VOLUME:-an22-mongo-data}
mongo_image=mongo:8.2 # 8.0 เปิดไม่ได้บน Linux kernel ≥ 6.19
web_port=${WEB_PORT:-14000}
base_url=${STACK_BASE_URL:-http://localhost:$web_port}
cookie_secure=${COOKIE_SECURE:-false}

compose() { docker compose -f "$repo/compose.stack.yaml" "$@"; }
container() { compose ps -q "$1" 2>/dev/null; }
running() { [[ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" == true ]]; }
svc_running() { local id; id=$(container "$1"); [[ -n "$id" ]] && running "$id"; }

# เงียบเมื่อผ่าน — พังแล้วแสดง output ท้าย
quiet() {
  local out
  if ! out=$("$@" 2>&1); then
    printf '%s\n' "$out" | tail -20 >&2
    return 1
  fi
}

# api ไม่มี wget / curl ใน image → ถามผ่าน busybox wget ของ lb-api (อยู่ network เดียวกัน)
api_ready() {
  local lb; lb=$(container lb-api)
  [[ -n "$lb" ]] && docker exec "$lb" wget -q -T 3 -O /dev/null "http://$1:8080/api/readyz" 2>/dev/null
}
web_healthy() {
  local id; id=$(container "$1")
  [[ -n "$id" && "$(docker inspect -f '{{.State.Health.Status}}' "$id" 2>/dev/null)" == healthy ]]
}
mongo_ok() { [[ "$(docker exec "$mongo_host" mongosh --quiet --eval 'db.runCommand({ ping: 1 }).ok' 2>/dev/null)" == 1 ]]; }
tunnel_ok() {
  local id; id=$(container tunnel)
  # ไม่ใช้ | grep -q: grep ออกก่อน → docker logs โดน SIGPIPE → pipefail ทำให้ล้มทั้งที่เจอ
  [[ -n "$id" ]] && running "$id" && [[ "$(docker logs "$id" 2>&1)" == *'Registered tunnel connection'* ]]
}

wait_for() { # <วินาที> <ชื่อ> <คำสั่ง…>
  local secs=$1 name=$2; shift 2
  for _ in $(seq 1 "$secs"); do
    "$@" && return 0
    sleep 1
  done
  echo "✘ $name ไม่พร้อมใน $secs วิ — ดู: scripts/stack.sh logs $name" >&2
  return 1
}

check() {
  local ok=true s
  for s in "$db_host" "$pgb_host"; do
    if running "$s"; then echo "✔ $s: รันอยู่"; else echo "✘ $s: ไม่ได้รัน"; ok=false; fi
  done
  if mongo_ok; then echo "✔ $mongo_host: ping"; else echo "✘ $mongo_host: ไม่ตอบ (login ไม่ได้)"; ok=false; fi
  for s in api1 api2; do
    if api_ready "$s"; then echo "✔ $s: /api/readyz"; else echo "✘ $s: ไม่พร้อม"; ok=false; fi
  done
  for s in web1 web2; do
    if web_healthy "$s"; then echo "✔ $s: healthy"; else echo "✘ $s: ไม่ healthy"; ok=false; fi
  done
  if curl -fs -o /dev/null "http://127.0.0.1:$web_port/healthz"; then
    echo "✔ lb-web: http://localhost:$web_port"
  else
    echo "✘ lb-web: http://localhost:$web_port ไม่ตอบ"; ok=false
  fi
  if [[ -n "$(container tunnel)" ]]; then
    if tunnel_ok; then echo "✔ tunnel: ต่อ Cloudflare แล้ว → $base_url"; else echo "✘ tunnel: ยังต่อ Cloudflare ไม่ได้ (logs tunnel)"; ok=false; fi
  else
    echo "· tunnel: ไม่ได้เปิด (เครื่องนี้เท่านั้น)"
  fi
  $ok
}

case "$cmd" in
  down)
    compose --profile public down
    echo "หยุด stack แล้ว ($db_host / $pgb_host / $mongo_host ยังรันอยู่)"
    exit 0
    ;;
  status)
    compose --profile public ps --format 'table {{.Service}}\t{{.Status}}'
    echo
    check
    exit
    ;;
  logs)
    compose --profile public logs -f --tail 100 "${services[@]}"
    exit
    ;;
esac

# ---------- up ----------
missing=()
for name in DB_APP_PASSWORD DB_PLATFORM_PASSWORD PII_KEYS PII_HASH_KEY JWT_SECRET SESSION_SECRET; do
  [[ -n "${!name:-}" ]] || missing+=("$name")
done
((${#missing[@]})) && { echo "ต้องตั้ง env (หรือ .env): ${missing[*]}" >&2; exit 2; }

# tunnel ที่รันอยู่แล้ว = ยังเปิดออกเน็ตต่อ
svc_running tunnel && public=true
if $public; then
  problems=()
  [[ -n "${TUNNEL_TOKEN:-}" ]] || problems+=("TUNNEL_TOKEN ว่าง (token จาก Cloudflare Zero Trust → Tunnels)")
  [[ "$base_url" == https://* ]] || problems+=("STACK_BASE_URL ต้องเป็น https://… (ตอนนี้ $base_url) — ลิงก์ตั้งรหัสผ่านของ owner")
  [[ "$cookie_secure" == true ]] || problems+=("COOKIE_SECURE ต้องเป็น true (ตอนนี้ $cookie_secure) — cookie session ต้องส่งเฉพาะ https")
  if ((${#problems[@]})); then
    echo "เปิดออกเน็ตไม่ได้ — แก้ใน .env ก่อน:" >&2
    printf '  - %s\n' "${problems[@]}" >&2
    exit 2
  fi
fi

docker network inspect "$network" >/dev/null 2>&1 || { echo "ไม่มี docker network $network (STACK_NETWORK)" >&2; exit 1; }
for c in "$db_host" "$pgb_host"; do
  running "$c" || { echo "container $c ไม่ได้รันอยู่ — docker start $c" >&2; exit 1; }
done
if running an22-web || running an22-api; then
  echo "stack เก่า (an22-api / an22-web ของ local-stack.sh) รันอยู่ — scripts/local-stack.sh down ก่อน" >&2
  exit 1
fi

if $build; then
  frontend_dir=$(cd "${FRONTEND_DIR:-$repo/../FrontEnd-An22}" && pwd)
  web_dir=$(cd "${WEB_DIR:-$repo/../an22-web}" && pwd)
  # Node ตาม .nvmrc ของหน้าบ้าน (web ใช้รุ่นเดียวกัน) — shell ของ script ไม่ได้โหลด nvm
  nvm_sh="${NVM_DIR:-$HOME/.nvm}/nvm.sh"
  if [[ -s "$nvm_sh" ]]; then
    set +u
    . "$nvm_sh"
    nvm use "$(cat "$frontend_dir/.nvmrc")" >/dev/null || { echo "nvm: ไม่มี Node $(cat "$frontend_dir/.nvmrc") — nvm install" >&2; exit 1; }
    set -u
  fi
  command -v npm >/dev/null || { echo "ไม่พบ npm — ติดตั้ง Node (nvm install) ก่อน" >&2; exit 1; }
  echo "== build an22-api:local"
  quiet docker build -t an22-api:local "$repo"
  echo "== build หน้าบ้าน ($frontend_dir)"
  (cd "$frontend_dir" && quiet npm run build)
  echo "== build an22-web:latest"
  (cd "$web_dir" && quiet npm run docker:build)
fi
for image in an22-api:local an22-web:latest; do
  docker image inspect "$image" >/dev/null 2>&1 || { echo "ไม่มี image $image — รันด้วย --build" >&2; exit 1; }
done

echo "== mongo ($mongo_host)"
if ! running "$mongo_host"; then
  if docker inspect "$mongo_host" >/dev/null 2>&1; then
    docker start "$mongo_host" >/dev/null
  else
    # ไม่เปิด port และไม่ตั้งรหัสผ่าน: เข้าถึงได้จากใน docker network นี้เท่านั้น
    docker run -d --name "$mongo_host" --network "$network" --restart unless-stopped \
      -v "$mongo_volume:/data/db" "$mongo_image" >/dev/null
  fi
fi
wait_for 30 "$mongo_host" mongo_ok
# เครื่องรีสตาร์ท → DB / Mongo กลับมาเองเหมือน stack
docker update --restart unless-stopped "$db_host" "$pgb_host" "$mongo_host" >/dev/null

profile=()
$public && profile=(--profile public)

if svc_running api1 || svc_running api2 || svc_running web1 || svc_running web2; then
  # รันอยู่แล้ว → สร้างใหม่ทีละตัว อีกตัวรับงานแทน (lb ข้ามตัวที่ไม่ตอบ, ถาม IP ใหม่จาก DNS ของ docker)
  echo "== stack รันอยู่ → สร้างใหม่ทีละตัว"
  quiet compose "${profile[@]}" up -d --no-recreate lb-api lb-web
  for s in api1 api2; do
    echo "   $s"
    quiet compose up -d --no-deps --force-recreate "$s"
    wait_for 120 "$s" api_ready "$s"
  done
  for s in web1 web2; do
    echo "   $s"
    quiet compose up -d --no-deps --force-recreate "$s"
    wait_for 60 "$s" web_healthy "$s"
  done
  echo "   lb-api, lb-web (โหลด config ใหม่)"
  quiet compose "${profile[@]}" up -d --no-deps lb-api lb-web
  for s in lb-api lb-web; do docker exec "$(container "$s")" nginx -s reload >/dev/null 2>&1 || true; done
  if $public; then
    echo "   tunnel"
    quiet compose --profile public up -d --no-deps tunnel
  fi
else
  echo "== เปิด stack"
  quiet compose "${profile[@]}" up -d
  for s in api1 api2; do wait_for 120 "$s" api_ready "$s"; done
  for s in web1 web2; do wait_for 60 "$s" web_healthy "$s"; done
fi
$public && { wait_for 30 tunnel tunnel_ok || true; }

echo "== เช็ค"
check
echo
echo "เครื่องนี้: http://localhost:$web_port"
$public && echo "ออกเน็ต:  $base_url"
exit 0
