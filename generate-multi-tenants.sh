#!/usr/bin/env bash
set -euo pipefail

RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[1;33m'
NC=$'\033[0m'

log_info() { printf "%s[INFO]%s %s\n" "$GREEN" "$NC" "$*"; }
log_warn() { printf "%s[WARN]%s %s\n" "$YELLOW" "$NC" "$*"; }
log_err() { printf "%s[ERR ]%s %s\n" "$RED" "$NC" "$*"; }

read_default() {
  local prompt="$1"
  local def="$2"
  local out
  read -r -p "$prompt" out || true
  if [[ -z "${out}" ]]; then
    printf "%s" "$def"
  else
    printf "%s" "$out"
  fi
}

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${REPO_ROOT}/multi-tenants"

TENANTS="${TENANTS:-}"
SUFFIX="${SUFFIX:-team}"
BASE_DOMAIN="${BASE_DOMAIN:-network.ovncr.vn}"
ACME_EMAIL="${ACME_EMAIL:-}"

if [[ -z "${TENANTS}" ]]; then
  TENANTS="$(read_default "Nhap so luong tenants: " "")"
fi
if ! [[ "${TENANTS}" =~ ^[0-9]+$ ]] || [[ "${TENANTS}" -lt 1 ]]; then
  log_err "So luong tenants khong hop le: '${TENANTS}'"
  exit 1
fi

SUFFIX="$(read_default "Nhap suffix (default: ${SUFFIX}): " "${SUFFIX}")"
BASE_DOMAIN="$(read_default "Nhap base domain (default: ${BASE_DOMAIN}): " "${BASE_DOMAIN}")"
if [[ -z "${ACME_EMAIL}" ]]; then
  ACME_EMAIL="$(read_default "Nhap ACME email (de trong neu muon tu sua sau): " "")"
fi

if [[ -d "${OUT_DIR}" ]]; then
  log_warn "Da ton tai folder 'multi-tenants/'."
  log_warn "Nhan Enter = KHONG clear. Muon clear phai go dung: Yes"
  local_clear="$(read_default "Clear setup cu va docker dang chay? (Yes/No, default No): " "No")"
  if [[ "${local_clear}" == "Yes" ]]; then
    log_warn "Dang stop stack cu (neu co)..."
    if [[ -f "${OUT_DIR}/compose.yml" ]]; then
      docker compose -f "${OUT_DIR}/compose.yml" -p "multi-tenants" down || true
    fi
    rm -rf "${OUT_DIR}"
  else
    log_info "Khong clear. Se overwrite file config (compose/config/scripts) trong multi-tenants/."
  fi
fi

mkdir -p "${OUT_DIR}"
mkdir -p "${OUT_DIR}/traefik/acme"
mkdir -p "${OUT_DIR}/pgbouncer"
mkdir -p "${OUT_DIR}/postgres/init"
mkdir -p "${OUT_DIR}/scripts-root"
mkdir -p "${OUT_DIR}/results"

ACL_PATH="${OUT_DIR}/ACL.json"
cat > "${ACL_PATH}" <<'EOF'
{
  "groups": {
    "group:gateway": [],
    "group:workspace": []
  },
  "tagOwners": {
    "tag:gateway": ["group:gateway"],
    "tag:workspace": ["group:workspace"]
  },
  "autoApprovers": {
    "routes": {
      "192.168.0.0/16": ["tag:gateway"]
    }
  },
  "acls": [
    {
      "action": "accept",
      "src": ["*"],
      "dst": ["*:*"]
    }
  ]
}
EOF

# Generate per-tenant scripts (LOGIN_SERVER hardcoded).
gen_client_scripts() {
  local tenant="$1"
  local login_server="$2"
  local target_dir="${OUT_DIR}/scripts-root/${tenant}"
  mkdir -p "${target_dir}"

  sed "s|^LOGIN_SERVER=\".*\"|LOGIN_SERVER=\"${login_server}\"|g" \
    "${REPO_ROOT}/template/client-setup/linux.sh" > "${target_dir}/linux.sh"
  sed "s|^LOGIN_SERVER=\".*\"|LOGIN_SERVER=\"${login_server}\"|g" \
    "${REPO_ROOT}/template/client-setup/gateway.sh" > "${target_dir}/gateway.sh"
  sed 's|^\$LOGIN_SERVER = ".*"|$LOGIN_SERVER = "'"${login_server}"'"|g' \
    "${REPO_ROOT}/template/client-setup/window.ps1" > "${target_dir}/window.ps1"

  chmod +x "${target_dir}/linux.sh" "${target_dir}/gateway.sh" || true
}

# Nginx: serve /usr/share/nginx/html which is scripts-root; autoindex enabled.
cat > "${OUT_DIR}/nginx.conf" <<'EOF'
server {
    listen 80;
    server_name _;
    root /usr/share/nginx/html;
    charset utf-8;

    autoindex on;
    autoindex_exact_size off;
    autoindex_localtime on;

    location ~ \.(sh|ps1)$ {
        default_type text/plain;
        add_header Content-Disposition inline always;
    }
}
EOF

# Postgres init SQL: create DBs for tenants.
POSTGRES_USER="headscale"
POSTGRES_DB="headscale"
POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-}"
if [[ -z "${POSTGRES_PASSWORD}" ]]; then
  POSTGRES_PASSWORD="$(openssl rand -hex 16)"
fi
PGBOUNCER_USER="pgbouncer"
PGBOUNCER_PASSWORD="${PGBOUNCER_PASSWORD:-}"
if [[ -z "${PGBOUNCER_PASSWORD}" ]]; then
  PGBOUNCER_PASSWORD="$(openssl rand -hex 16)"
fi

INIT_SQL="${OUT_DIR}/postgres/init/00-init.sql"
{
  echo "CREATE USER ${POSTGRES_USER} WITH PASSWORD '${POSTGRES_PASSWORD}';"
  echo "ALTER USER ${POSTGRES_USER} CREATEDB;"
  echo ""
  for i in $(seq 1 "${TENANTS}"); do
    echo "CREATE DATABASE hs_${SUFFIX}_${i} OWNER ${POSTGRES_USER};"
  done
} > "${INIT_SQL}"

# PgBouncer config.
cat > "${OUT_DIR}/pgbouncer/userlist.txt" <<EOF
"${POSTGRES_USER}" "${POSTGRES_PASSWORD}"
"${PGBOUNCER_USER}" "${PGBOUNCER_PASSWORD}"
EOF

DBLIST="${OUT_DIR}/pgbouncer/databases.ini"
{
  for i in $(seq 1 "${TENANTS}"); do
    echo "hs_${SUFFIX}_${i} = host=postgres port=5432 dbname=hs_${SUFFIX}_${i}"
  done
} > "${DBLIST}"

cat > "${OUT_DIR}/pgbouncer/pgbouncer.ini" <<'EOF'
[pgbouncer]
listen_addr = 0.0.0.0
listen_port = 6432
auth_type = md5
auth_file = /etc/pgbouncer/userlist.txt

pool_mode = transaction
max_client_conn = 5000
default_pool_size = 20
reserve_pool_size = 5
reserve_pool_timeout = 5

ignore_startup_parameters = extra_float_digits

admin_users = pgbouncer
stats_users = pgbouncer

log_connections = 0
log_disconnections = 0
verbose = 0
EOF

# Compose skeleton.
COMPOSE="${OUT_DIR}/compose.yml"
cat > "${COMPOSE}" <<EOF
services:
  traefik:
    image: traefik:v3.0
    container_name: traefik
    restart: unless-stopped
    command:
      - "--entrypoints.web.address=:80"
      - "--entrypoints.websecure.address=:443"
      - "--providers.docker=true"
      - "--providers.docker.exposedByDefault=false"
      - "--certificatesresolvers.letsencrypt.acme.email=${ACME_EMAIL}"
      - "--certificatesresolvers.letsencrypt.acme.storage=/acme/acme.json"
      - "--certificatesresolvers.letsencrypt.acme.httpchallenge.entrypoint=web"
      - "--log.level=INFO"
      - "--api.dashboard=true"
      - "--api.insecure=true"
    ports:
      - "80:80"
      - "443:443"
      - "8080:8080"
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
      - ./traefik/acme:/acme

  postgres:
    image: postgres:16-alpine
    container_name: postgres
    restart: unless-stopped
    environment:
      POSTGRES_PASSWORD: "${POSTGRES_PASSWORD}"
      POSTGRES_USER: "postgres"
      POSTGRES_DB: "postgres"
    volumes:
      - ./postgres/data:/var/lib/postgresql/data
      - ./postgres/init:/docker-entrypoint-initdb.d:ro
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U postgres"]
      interval: 5s
      timeout: 3s
      retries: 30

  pgbouncer:
    image: edoburu/pgbouncer:latest
    container_name: pgbouncer
    restart: unless-stopped
    depends_on:
      postgres:
        condition: service_healthy
    environment:
      DB_USER: "${PGBOUNCER_USER}"
      DB_PASSWORD: "${PGBOUNCER_PASSWORD}"
    volumes:
      - ./pgbouncer/pgbouncer.ini:/etc/pgbouncer/pgbouncer.ini:ro
      - ./pgbouncer/userlist.txt:/etc/pgbouncer/userlist.txt:ro
      - ./pgbouncer/databases.ini:/etc/pgbouncer/databases.ini:ro
    command: ["/bin/sh", "-lc", "cat /etc/pgbouncer/databases.ini >> /etc/pgbouncer/pgbouncer.ini && exec /entrypoint.sh /etc/pgbouncer/pgbouncer.ini"]
    ports:
      - "6432:6432"

  scripts:
    image: nginx:alpine
    container_name: scripts
    restart: unless-stopped
    volumes:
      - ./scripts-root:/usr/share/nginx/html:ro
      - ./nginx.conf:/etc/nginx/conf.d/default.conf:ro
    labels:
      - "traefik.enable=true"
      - "traefik.http.routers.scripts.entrypoints=websecure"
      - "traefik.http.routers.scripts.tls.certresolver=letsencrypt"
      - "traefik.http.services.scripts.loadbalancer.server.port=80"
EOF

for i in $(seq 1 "${TENANTS}"); do
  tenant="${SUFFIX}-${i}"
  hs_container="headscale-${tenant}"
  hp_container="headplane-${tenant}"

  hs_host="headscale-${tenant}.${BASE_DOMAIN}"
  hp_host="headplane-${tenant}.${BASE_DOMAIN}"
  tn_domain="tailnet-${tenant}.${BASE_DOMAIN}"
  dl_host="download-${tenant}.${BASE_DOMAIN}"
  login_server="https://${hs_host}"

  tenant_dir="${OUT_DIR}/tenants/${tenant}"
  mkdir -p "${tenant_dir}/headscale"
  mkdir -p "${tenant_dir}/headplane"
  mkdir -p "${tenant_dir}/headscale/data"
  mkdir -p "${tenant_dir}/headplane/data"

  # headscale config (postgres via pgbouncer, policy in DB).
  cat > "${tenant_dir}/headscale/config.yaml" <<EOF
server_url: ${login_server}
listen_addr: 0.0.0.0:8080

database:
  type: postgres
  debug: false
  gorm:
    prepare_stmt: false
    parameterized_queries: true
    skip_err_record_not_found: true
    slow_threshold: 1000
  postgres:
    host: pgbouncer
    port: 6432
    name: hs_${tenant}
    user: ${POSTGRES_USER}
    pass: ${POSTGRES_PASSWORD}
    max_open_conns: 5
    max_idle_conns: 5
    conn_max_idle_time_secs: 3600
    ssl: false

prefixes:
  v4: 100.64.0.0/10
  v6: fd7a:115c:a1e0::/48
  allocation: sequential

private_key_path: /var/lib/headscale/private.key
noise:
  private_key_path: /var/lib/headscale/noise_private.key

log:
  level: info

policy:
  mode: database

dns:
  magic_dns: true
  base_domain: ${tn_domain}
  override_local_dns: true
  nameservers:
    global:
      - 1.1.1.1
      - 8.8.8.8
  extra_records_path: /etc/headscale/dns_records.json

derp:
  server:
    enabled: false
  auto_update_enabled: true
  urls:
    - https://controlplane.tailscale.com/derpmap/default

unix_socket: /var/run/headscale/headscale.sock
EOF

  # keep template dns_records.json as empty/unchanged copy
  cp -f "${REPO_ROOT}/template/headscale/dns_records.json" "${tenant_dir}/headscale/dns_records.json"

  # headplane config
  cookie_secret="$(openssl rand -hex 16 | cut -c1-32)"
  admin_pass="$(openssl rand -hex 12)"
  cat > "${tenant_dir}/headplane/config.yaml" <<EOF
server:
  host: "0.0.0.0"
  port: 3000
  cookie_secret: "${cookie_secret}"
  cookie_secure: true

headscale:
  url: "http://${hs_container}:8080"
  public_url: "https://${hs_host}"
  config_path: "/etc/headscale/config.yaml"
  dns_records_path: "/etc/headscale/dns_records.json"
  config_strict: true

integration:
  docker:
    enabled: true
    container_name: "${hs_container}"
    socket: "unix:///var/run/docker.sock"

auth:
  local_admin:
    enabled: true
    username: "admin"
    password: "${admin_pass}"

ui:
  tailnet_name: "My Tailnet"
  base_domain: "${tn_domain}"
EOF

  # scripts for tenant
  gen_client_scripts "${tenant}" "${login_server}"

  # append tenant services to compose
  cat >> "${COMPOSE}" <<EOF

  ${hs_container}:
    image: headscale/headscale:latest
    container_name: ${hs_container}
    command: serve
    restart: unless-stopped
    depends_on:
      pgbouncer:
        condition: service_started
    volumes:
      - ./tenants/${tenant}/headscale/config.yaml:/etc/headscale/config.yaml:ro
      - ./tenants/${tenant}/headscale/dns_records.json:/etc/headscale/dns_records.json:ro
      - ./tenants/${tenant}/headscale/data:/var/lib/headscale
      - ./ACL.json:/etc/headscale/ACL.json:ro
    labels:
      - "me.tale.headplane.target=${hs_container}"
      - "traefik.enable=true"
      - "traefik.http.routers.${hs_container}.rule=Host(\`${hs_host}\`)"
      - "traefik.http.routers.${hs_container}.entrypoints=websecure"
      - "traefik.http.routers.${hs_container}.tls.certresolver=letsencrypt"
      - "traefik.http.services.${hs_container}.loadbalancer.server.port=8080"
      - "traefik.http.routers.${hs_container}.middlewares=cors-${hs_container}"
      - "traefik.http.middlewares.cors-${hs_container}.headers.accesscontrolallowheaders=*"
      - "traefik.http.middlewares.cors-${hs_container}.headers.accesscontrolallowmethods=GET,POST,PUT"
      - "traefik.http.middlewares.cors-${hs_container}.headers.accesscontrolalloworiginlist=https://${hp_host}"

  ${hp_container}:
    image: ghcr.io/tale/headplane:latest
    container_name: ${hp_container}
    restart: unless-stopped
    depends_on:
      - ${hs_container}
    volumes:
      - ./tenants/${tenant}/headplane/config.yaml:/etc/headplane/config.yaml:ro
      - ./tenants/${tenant}/headplane/data:/var/lib/headplane
      - ./tenants/${tenant}/headscale/config.yaml:/etc/headscale/config.yaml:ro
      - ./tenants/${tenant}/headscale/dns_records.json:/etc/headscale/dns_records.json:ro
      - /var/run/docker.sock:/var/run/docker.sock:ro
    labels:
      - "traefik.enable=true"
      - "traefik.http.routers.${hp_container}.rule=Host(\`${hp_host}\`)"
      - "traefik.http.routers.${hp_container}.entrypoints=websecure"
      - "traefik.http.routers.${hp_container}.tls.certresolver=letsencrypt"
      - "traefik.http.services.${hp_container}.loadbalancer.server.port=3000"

  download-${tenant}:
    image: nginx:alpine
    container_name: download-${tenant}
    restart: unless-stopped
    volumes:
      - ./scripts-root/${tenant}:/usr/share/nginx/html:ro
      - ./nginx.conf:/etc/nginx/conf.d/default.conf:ro
    labels:
      - "traefik.enable=true"
      - "traefik.http.routers.download-${tenant}.rule=Host(\`${dl_host}\`)"
      - "traefik.http.routers.download-${tenant}.entrypoints=websecure"
      - "traefik.http.routers.download-${tenant}.tls.certresolver=letsencrypt"
      - "traefik.http.services.download-${tenant}.loadbalancer.server.port=80"
EOF
done

cat > "${OUT_DIR}/.env" <<EOF
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}
PGBOUNCER_PASSWORD=${PGBOUNCER_PASSWORD}
EOF

log_info "Da generate xong: ${OUT_DIR}"
if ! command -v docker >/dev/null 2>&1; then
  log_err "Khong tim thay 'docker' trong PATH. Script da generate file, nhung khong the chay compose/verify/bootstrap."
  log_err "Hay cai Docker + Docker Compose v2 (lenh: 'docker compose'), sau do chay lai script."
  exit 127
fi

log_info "Dang chay: docker compose up -d"
docker compose -f "${COMPOSE}" -p "multi-tenants" up -d

log_info "Dang verify containers..."
ok_tenants=()
bad_tenants=()
for i in $(seq 1 "${TENANTS}"); do
  tenant="${SUFFIX}-${i}"
  hs_container="headscale-${tenant}"
  hp_container="headplane-${tenant}"
  dl_container="download-${tenant}"

  bad=0
  for c in "${hs_container}" "${hp_container}" "${dl_container}"; do
    st="$(docker inspect -f '{{.State.Status}}' "${c}" 2>/dev/null || echo "missing")"
    if [[ "${st}" != "running" ]]; then
      bad=1
    fi
  done
  if [[ "${bad}" -eq 1 ]]; then
    bad_tenants+=("${tenant}")
    log_err "Tenant ${tenant} bi loi (container khong running)."
  else
    ok_tenants+=("${tenant}")
    log_info "Tenant ${tenant} OK."
  fi
done

if [[ "${#bad_tenants[@]}" -gt 0 ]]; then
  log_warn "Tenant loi: ${bad_tenants[*]}"
fi

# Bootstrap Headscale objects for OK tenants.
for tenant in "${ok_tenants[@]}"; do
  hs_container="headscale-${tenant}"
  out_file="${OUT_DIR}/results/${tenant}.txt"
  chmod 600 "${out_file}" 2>/dev/null || true

  {
    echo "=== ${tenant} ==="
    echo "timestamp: $(date -Is)"
    echo ""

    echo "## apikeys create"
    docker exec -i "${hs_container}" headscale apikeys create 2>&1
    echo ""

    echo "## users create admin -d Admin -o json"
    user_json="$(docker exec -i "${hs_container}" headscale users create admin -d Admin -o json 2>&1 || true)"
    echo "${user_json}"
    echo ""

    user_id="$(printf "%s" "${user_json}" | python3 -c 'import json,sys; import re; s=sys.stdin.read().strip();\ntry:\n  print(json.loads(s).get(\"id\",\"\"))\nexcept Exception:\n  m=re.search(r\"\\\"id\\\"\\s*:\\s*(\\d+)\", s)\n  print(m.group(1) if m else \"\")' )"
    if [[ -z "${user_id}" ]]; then
      echo "WARN: khong parse duoc user_id; bo qua preauthkeys"
      echo ""
    else
      echo "parsed_user_id: ${user_id}"
      echo ""

      echo "## preauthkeys create (gateway)"
      docker exec -i "${hs_container}" headscale preauthkeys create --user "${user_id}" --tags tag:gateway --reusable 2>&1
      echo ""

      echo "## preauthkeys create (workspace)"
      docker exec -i "${hs_container}" headscale preauthkeys create --user "${user_id}" --tags tag:workspace --reusable 2>&1
      echo ""
    fi

    echo "## policy set -f /etc/headscale/ACL.json"
    docker exec -i "${hs_container}" headscale policy set -f /etc/headscale/ACL.json 2>&1
    echo ""
  } > "${out_file}"

  log_info "Da luu ket qua bootstrap: ${out_file}"
done

log_info "Hoan tat."
