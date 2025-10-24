#!/usr/bin/env bash
set -euo pipefail

# ===== EDIT IF YOU WANT DIFFERENT DEFAULTS =====
DOMAIN="uniapp.co.in"
SUBDOMAIN="cloud"                      # FQDN => cloud.uniapp.co.in
LE_EMAIL="admin@uniapp.co.in"          # Let's Encrypt email
PREFERRED_DATA="/mnt/ssdcloud"         # will fallback to /opt/nextcloud-data
NEXTCLOUD_TAG="29.0.8-apache"          # pin for reproducibility
MARIADB_TAG="11.4"
REDIS_TAG="7.2-alpine"
TRAEFIK_TAG="2.11"
# If using Cloudflare DNS challenge, export CF_API_TOKEN before running OR set below:
CF_API_TOKEN_DEFAULT=""                # leave blank to use HTTP-01
# ===============================================

FQDN="${SUBDOMAIN}.${DOMAIN}"
CF_API_TOKEN="${CF_API_TOKEN:-$CF_API_TOKEN_DEFAULT}"

[[ $EUID -eq 0 ]] || { echo "Run as root: sudo bash $0"; exit 1; }

# --- Choose data root ---
DATA_ROOT="$PREFERRED_DATA"
if [[ ! -d "$DATA_ROOT" || ! -w "$DATA_ROOT" ]]; then
  DATA_ROOT="/opt/nextcloud-data"
fi

APP_DIR="${DATA_ROOT}/stack"
NC_DATA="${DATA_ROOT}/nextcloud"
DB_DATA="${DATA_ROOT}/mariadb"
REDIS_DATA="${DATA_ROOT}/redis"
LE_DATA="${DATA_ROOT}/letsencrypt"
PHPOV_DIR="${DATA_ROOT}/php-overrides"
TRAEFIK_DIR="${DATA_ROOT}/traefik"

mkdir -p "$APP_DIR" "$NC_DATA" "$DB_DATA" "$REDIS_DATA" "$LE_DATA" "$PHPOV_DIR" "$TRAEFIK_DIR"

# --- Install Docker & compose plugin (Ubuntu) ---
if ! command -v docker >/dev/null 2>&1; then
  apt-get update -y
  apt-get install -y ca-certificates curl gnupg lsb-release
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
  chmod a+r /etc/apt/keyrings/docker.gpg
  echo \
    "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu \
    $(. /etc/os-release; echo $UBUNTU_CODENAME) stable" | tee /etc/apt/sources.list.d/docker.list >/dev/null
  apt-get update -y
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  systemctl enable --now docker
fi

# --- Generate credentials ---
gen() { openssl rand -base64 24 | tr -d '\n'; }
MYSQL_ROOT_PASSWORD="$(gen)"
MYSQL_PASSWORD="$(gen)"
NC_ADMIN_USER="admin"
NC_ADMIN_PASS="$(gen)"

# --- .env for compose ---
cat > "${APP_DIR}/.env" <<EOF
FQDN=${FQDN}
LE_EMAIL=${LE_EMAIL}
NEXTCLOUD_TAG=${NEXTCLOUD_TAG}
MARIADB_TAG=${MARIADB_TAG}
REDIS_TAG=${REDIS_TAG}
TRAEFIK_TAG=${TRAEFIK_TAG}
DATA_ROOT=${DATA_ROOT}
APP_DIR=${APP_DIR}
NC_DATA=${NC_DATA}
DB_DATA=${DB_DATA}
REDIS_DATA=${REDIS_DATA}
LE_DATA=${LE_DATA}
PHPOV_DIR=${PHPOV_DIR}
TRAEFIK_DIR=${TRAEFIK_DIR}
MYSQL_DATABASE=nextcloud
MYSQL_USER=nextcloud
MYSQL_PASSWORD=${MYSQL_PASSWORD}
MYSQL_ROOT_PASSWORD=${MYSQL_ROOT_PASSWORD}
NC_ADMIN_USER=${NC_ADMIN_USER}
NC_ADMIN_PASS=${NC_ADMIN_PASS}
CF_API_TOKEN=${CF_API_TOKEN}
EOF

# --- PHP overrides (big uploads, sane memory) ---
cat > "${PHPOV_DIR}/uploads.ini" <<'EOF'
file_uploads=On
memory_limit=512M
upload_max_filesize=2G
post_max_size=2G
max_execution_time=3600
output_buffering=4096
opcache.enable=1
opcache.interned_strings_buffer=16
opcache.max_accelerated_files=20000
opcache.memory_consumption=192
opcache.save_comments=1
EOF

# --- Traefik dynamic config (HSTS, compression) ---
cat > "${TRAEFIK_DIR}/dynamic.yml" <<'EOF'
http:
  middlewares:
    hsts:
      headers:
        stsSeconds: 31536000
        stsIncludeSubdomains: true
        stsPreload: true
    gzip:
      compress: {}
EOF

# --- Compose file ---
cat > "${APP_DIR}/docker-compose.yml" <<'EOF'
services:
  traefik:
    image: traefik:${TRAEFIK_TAG}
    container_name: traefik
    restart: unless-stopped
    command:
      - --providers.docker=true
      - --providers.docker.exposedByDefault=false
      - --providers.file.filename=/dynamic/dynamic.yml
      - --entrypoints.web.address=:80
      - --entrypoints.websecure.address=:443
      - --entrypoints.websecure.http3=true
      - --api.dashboard=false
      - --log.level=INFO
      # ACME (LE)
      - --certificatesresolvers.le.acme.email=${LE_EMAIL}
      - --certificatesresolvers.le.acme.storage=/letsencrypt/acme.json
      # Challenge selection: DNS if CF token provided, else HTTP-01
      - --certificatesresolvers.le.acme.httpchallenge=true
      - --certificatesresolvers.le.acme.httpchallenge.entrypoint=web
    environment:
      - CF_DNS_API_TOKEN=${CF_API_TOKEN}
    ports:
      - "80:80"
      - "443:443/udp"
      - "443:443"
    volumes:
      - ${LE_DATA}:/letsencrypt
      - ${TRAEFIK_DIR}/dynamic.yml:/dynamic/dynamic.yml:ro
      - /var/run/docker.sock:/var/run/docker.sock:ro

  db:
    image: mariadb:${MARIADB_TAG}
    container_name: nc-db
    restart: unless-stopped
    command:
      - --transaction-isolation=READ-COMMITTED
      - --character-set-server=utf8mb4
      - --collation-server=utf8mb4_general_ci
      - --innodb-file-per-table=1
      - --skip-innodb-read-only-compressed
    environment:
      - MYSQL_ROOT_PASSWORD=${MYSQL_ROOT_PASSWORD}
      - MYSQL_PASSWORD=${MYSQL_PASSWORD}
      - MYSQL_DATABASE=${MYSQL_DATABASE}
      - MYSQL_USER=${MYSQL_USER}
    volumes:
      - ${DB_DATA}:/var/lib/mysql

  redis:
    image: redis:${REDIS_TAG}
    container_name: nc-redis
    restart: unless-stopped
    command: ["redis-server", "--appendonly", "yes"]
    volumes:
      - ${REDIS_DATA}:/data

  nextcloud:
    image: nextcloud:${NEXTCLOUD_TAG}
    container_name: nextcloud
    restart: unless-stopped
    depends_on:
      - db
      - redis
      - traefik
    environment:
      - MYSQL_PASSWORD=${MYSQL_PASSWORD}
      - MYSQL_DATABASE=${MYSQL_DATABASE}
      - MYSQL_USER=${MYSQL_USER}
      - MYSQL_HOST=db
      - NEXTCLOUD_TRUSTED_DOMAINS=${FQDN}
      - NEXTCLOUD_ADMIN_USER=${NC_ADMIN_USER}
      - NEXTCLOUD_ADMIN_PASSWORD=${NC_ADMIN_PASS}
      - PHP_MEMORY_LIMIT=512M
    labels:
      - traefik.enable=true
      - traefik.http.routers.nc.rule=Host(`${FQDN}`)
      - traefik.http.routers.nc.entrypoints=websecure
      - traefik.http.routers.nc.tls=true
      - traefik.http.routers.nc.tls.certresolver=le
      - traefik.http.middlewares.nc-combo.chain.middlewares=hsts,gzip
      - traefik.http.routers.nc.middlewares=nc-combo
    volumes:
      - ${NC_DATA}:/var/www/html
      - ${PHPOV_DIR}/uploads.ini:/usr/local/etc/php/conf.d/uploads.ini:ro

  cron:
    image: nextcloud:${NEXTCLOUD_TAG}
    container_name: nc-cron
    restart: unless-stopped
    entrypoint: /cron.sh
    depends_on:
      - nextcloud
    volumes:
      - ${NC_DATA}:/var/www/html

networks:
  default:
    name: nextcloud-net
    external: false
EOF

# If CF token present, switch Traefik to DNS challenge (safer behind Cloudflare proxy)
if [[ -n "$CF_API_TOKEN" ]]; then
  sed -i '/httpchallenge/ d' "${APP_DIR}/docker-compose.yml"
  sed -i '/certificatesresolvers.le.acme.storage/a \      - --certificatesresolvers.le.acme.dnschallenge=true\n      - --certificatesresolvers.le.acme.dnschallenge.provider=cloudflare' "${APP_DIR}/docker-compose.yml"
fi

# Permissions for ACME storage
touch "${LE_DATA}/acme.json" && chmod 600 "${LE_DATA}/acme.json"

# --- Bring up the stack ---
cd "$APP_DIR"
docker compose pull
docker compose up -d

# --- Wait for Nextcloud to be ready to accept occ (first run can take a bit) ---
echo "Waiting for Nextcloud to initialize..."
for i in {1..60}; do
  if docker compose exec -T nextcloud php -v >/dev/null 2>&1; then break; fi
  sleep 3
done

# --- Post-init hardening/config in Nextcloud ---
echo "Configuring Nextcloud (Redis, cron, overwrite URL, big previews)..."
docker compose exec -T nextcloud bash -lc "sudo -u www-data php occ config:system:set memcache.local --value='\\OC\\Memcache\\Redis'"
docker compose exec -T nextcloud bash -lc "sudo -u www-data php occ config:system:set memcache.locking --value='\\OC\\Memcache\\Redis'"
docker compose exec -T nextcloud bash -lc "sudo -u www-data php occ config:system:set redis --type=json --value='{\"host\":\"redis\",\"port\":6379}'"
docker compose exec -T nextcloud bash -lc "sudo -u www-data php occ background:cron"
docker compose exec -T nextcloud bash -lc "sudo -u www-data php occ config:system:set overwrite.cli.url --value='https://${FQDN}'" || true

# --- Print credentials & next steps ---
cat <<OUT

==============================================================
✅ Nextcloud is deploying behind Traefik.

URL:            https://${FQDN}
Admin user:     ${NC_ADMIN_USER}
Admin password: ${NC_ADMIN_PASS}

MySQL user:     ${MYSQL_USER}
MySQL pass:     ${MYSQL_PASSWORD}
MySQL root:     ${MYSQL_ROOT_PASSWORD}

Data root:      ${DATA_ROOT}
Compose dir:    ${APP_DIR}

If you're using Cloudflare:
  - With CF proxy (orange cloud) ON, you MUST use DNS challenge (set CF_API_TOKEN).
  - If using HTTP-01, keep DNS "DNS only" (grey cloud) until cert is issued.

Update in future:
  cd ${APP_DIR} && docker compose pull && docker compose up -d

Backup (hot, cheap):
  docker compose exec -T db mysqldump -u root -p${MYSQL_ROOT_PASSWORD} nextcloud | gzip > ${DATA_ROOT}/db-$(date +%F).sql.gz
  rsync -aHAX ${NC_DATA}/ ${DATA_ROOT}/files-backup/

Tweak PHP (override file):
  ${PHPOV_DIR}/uploads.ini

All done.
==============================================================
OUT
