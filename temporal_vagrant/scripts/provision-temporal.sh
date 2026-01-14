#!/usr/bin/env bash
# /vagrant/scripts/provision-temporal.sh
set -euo pipefail
IFS=$'\n\t'

LOG=/var/log/provision-temporal.log
exec > >(tee -a "$LOG") 2>&1

echo "=== START Temporal provision: $(date -u) ==="

export COMPOSE_PROJECT_NAME="temporalstack"
NET="${COMPOSE_PROJECT_NAME}_default"

STACK_DIR="/vagrant/temporal-stack"
TLS_DIR="$STACK_DIR/tls"
DYN_DIR="$STACK_DIR/dynamic_config"
COMPOSE="$STACK_DIR/docker-compose.yml"
PROM_CONFIG="$STACK_DIR/prometheus.yml"
CADDYFILE="$STACK_DIR/Caddyfile"
CA_EXPORT="/vagrant/temporal-ca.pem"

VM_IP="192.168.2.12"

TEMPORAL_AUTO_SETUP_VERSION="1.29.1"
TEMPORAL_UI_VERSION="2.34.0"
TEMPORAL_ADMINTOOLS_TAG="1.29"
COMPOSE_FALLBACK_VERSION="v2.24.6"

MODE="${1:-all}"

mkdir -p "$STACK_DIR" "$TLS_DIR" "$DYN_DIR"
cd "$STACK_DIR"

export DEBIAN_FRONTEND=noninteractive

pick_compose() {
  if docker compose version >/dev/null 2>&1; then
    echo "docker compose"
  else
    echo "docker-compose"
  fi
}

wait_for_http_on_network() {
  local name="$1"
  local url="$2"
  local tries=60
  local delay=2

  echo ">>> Waiting for ${name} to be ready: ${url}"
  for _ in $(seq 1 "$tries"); do
    if docker run --rm --network "${NET}" curlimages/curl:8.6.0 -fsS "${url}" >/dev/null 2>&1; then
      echo ">>> ${name} is ready."
      return 0
    fi
    sleep "$delay"
  done

  echo "ERROR: ${name} not ready after $((tries*delay))s"
  return 1
}

echo ">>> Installing base dependencies"
apt-get update -y
apt-get install -y --no-install-recommends \
  ca-certificates curl jq openssl gnupg lsb-release unzip netcat-openbsd \
  postgresql-client coreutils

echo ">>> Installing Docker"
if ! command -v docker >/dev/null 2>&1; then
  apt-get install -y --no-install-recommends docker.io
fi
systemctl enable --now docker
usermod -aG docker vagrant || true

echo ">>> Installing Docker Compose (portable)"
if docker compose version >/dev/null 2>&1; then
  echo "Compose v2 already available"
else
  if apt-cache show docker-compose-plugin >/dev/null 2>&1; then
    apt-get install -y docker-compose-plugin || true
  fi
  if ! docker compose version >/dev/null 2>&1; then
    if apt-cache show docker-compose >/dev/null 2>&1; then
      apt-get install -y docker-compose || true
    fi
  fi
  if ! docker compose version >/dev/null 2>&1 && ! command -v docker-compose >/dev/null 2>&1; then
    echo "Downloading docker-compose binary (${COMPOSE_FALLBACK_VERSION})"
    curl -fsSL "https://github.com/docker/compose/releases/download/${COMPOSE_FALLBACK_VERSION}/docker-compose-$(uname -s)-$(uname -m)" \
      -o /usr/local/bin/docker-compose
    chmod +x /usr/local/bin/docker-compose
  fi
fi

DOCKER_COMPOSE_CMD="$(pick_compose)"
echo "Compose cmd: ${DOCKER_COMPOSE_CMD}"

###############################################################################
# TLS (Local CA + server cert) for Caddy HTTPS
###############################################################################
echo ">>> Ensuring TLS materials"
cd "$TLS_DIR"

if [[ ! -f ca.key || ! -f ca.pem ]]; then
  openssl genrsa -out ca.key 4096
  openssl req -x509 -new -nodes -key ca.key -sha256 -days 825 \
    -subj "/CN=Temporal Local CA" -out ca.pem
fi

if [[ ! -f server.key || ! -f server.pem ]]; then
  openssl genrsa -out server.key 4096
  openssl req -new -key server.key -subj "/CN=temporal.local" -out server.csr

  cat > v3ext.cnf <<EOF
[ v3_req ]
subjectAltName = @alt_names
[ alt_names ]
DNS.1 = localhost
DNS.2 = temporal.local
IP.1 = 127.0.0.1
IP.2 = ${VM_IP}
EOF

  openssl x509 -req -in server.csr -CA ca.pem -CAkey ca.key -CAcreateserial \
    -out server.pem -days 825 -sha256 -extfile v3ext.cnf -extensions v3_req

  rm -f server.csr v3ext.cnf
fi

chmod 600 ca.key server.key || true
chmod 644 ca.pem server.pem || true

cp -f "$TLS_DIR/ca.pem" "$CA_EXPORT"
chmod 0644 "$CA_EXPORT"

cp -f "$TLS_DIR/ca.pem" /usr/local/share/ca-certificates/temporal-local-ca.crt
update-ca-certificates || true

###############################################################################
# Dynamic config
###############################################################################
echo ">>> Ensuring dynamic config exists"
mkdir -p "$DYN_DIR"
DYN_FILE="$DYN_DIR/dynamicconfig.yaml"
if [[ ! -f "$DYN_FILE" ]]; then
  echo "{}" > "$DYN_FILE"
fi

###############################################################################
# Prometheus scrape config (for Temporal metrics)
###############################################################################
echo ">>> Writing Prometheus config"
cat > "$PROM_CONFIG" <<'YAML'
global:
  scrape_interval: 15s
scrape_configs:
  - job_name: 'temporal'
    static_configs:
      - targets: ['temporal:8000']
YAML

###############################################################################
# Caddyfile (NO prefix-stripping; apps are configured for subpaths)
###############################################################################
echo ">>> Writing Caddyfile"
cat > "$CADDYFILE" <<'EOF'
:8088 {
  tls /etc/caddy/certs/server.pem /etc/caddy/certs/server.key

  route {
    handle /prometheus {
      redir /prometheus/ 308
    }
    handle /grafana {
      redir /grafana/ 308
    }

    # Prometheus serves from /prometheus (no strip)
    handle /prometheus/* {
      reverse_proxy prometheus:9090
    }

    # Grafana serves from /grafana (no strip)
    handle /grafana/* {
      reverse_proxy grafana:3000
    }

    # Temporal UI default
    handle {
      reverse_proxy temporal-web:8080
    }
  }
}
EOF

###############################################################################
# docker-compose.yml
# - Grafana configured for /grafana
# - Prometheus configured for /prometheus
###############################################################################
echo ">>> Writing docker-compose.yml"
cat > "$COMPOSE" <<YAML
services:
  postgres:
    image: postgres:16
    restart: unless-stopped
    environment:
      POSTGRES_USER: temporal
      POSTGRES_PASSWORD: temporal
      POSTGRES_DB: temporal
    ports:
      - "5432:5432"
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U temporal -d temporal"]
      interval: 5s
      timeout: 3s
      retries: 30

  temporal:
    image: temporalio/auto-setup:${TEMPORAL_AUTO_SETUP_VERSION}
    restart: unless-stopped
    depends_on:
      postgres:
        condition: service_healthy
    environment:
      - DB=postgres12
      - DB_PORT=5432
      - POSTGRES_USER=temporal
      - POSTGRES_PWD=temporal
      - POSTGRES_SEEDS=postgres
      - DYNAMIC_CONFIG_FILE_PATH=/etc/temporal/config/dynamicconfig/dynamicconfig.yaml
      - PROMETHEUS_ENDPOINT=0.0.0.0:8000
    ports:
      - "7233:7233"
    volumes:
      - ./dynamic_config:/etc/temporal/config/dynamicconfig:ro

  temporal-web:
    image: temporalio/ui:${TEMPORAL_UI_VERSION}
    restart: unless-stopped
    depends_on:
      - temporal
    environment:
      - TEMPORAL_ADDRESS=temporal:7233
    ports:
      - "8080:8080"
    healthcheck:
      test: ["CMD-SHELL", "wget -qO- http://localhost:8080/ >/dev/null 2>&1 || exit 1"]
      interval: 10s
      timeout: 5s
      retries: 30

  prometheus:
    image: prom/prometheus:v2.52.0
    restart: unless-stopped
    command:
      - "--config.file=/etc/prometheus/prometheus.yml"
      - "--web.route-prefix=/prometheus"
      - "--web.external-url=https://${VM_IP}:8088/prometheus"
    volumes:
      - ./prometheus.yml:/etc/prometheus/prometheus.yml:ro
    ports:
      - "9090:9090"
    healthcheck:
      test: ["CMD-SHELL", "wget -qO- http://localhost:9090/prometheus/-/ready >/dev/null 2>&1 || exit 1"]
      interval: 10s
      timeout: 5s
      retries: 30

  grafana:
    image: grafana/grafana:11.2.0
    restart: unless-stopped
    environment:
      - GF_SERVER_ROOT_URL=%(protocol)s://%(domain)s:%(http_port)s/grafana/
      - GF_SERVER_SERVE_FROM_SUB_PATH=true
    ports:
      - "3000:3000"
    healthcheck:
      test: ["CMD-SHELL", "wget -qO- http://localhost:3000/api/health >/dev/null 2>&1 || exit 1"]
      interval: 10s
      timeout: 5s
      retries: 30

  caddy:
    image: caddy:2.8.4
    restart: unless-stopped
    depends_on:
      - temporal-web
      - prometheus
      - grafana
    ports:
      - "8088:8088"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ./tls:/etc/caddy/certs:ro
YAML

###############################################################################
# Start Postgres first
###############################################################################
cd "$STACK_DIR"
echo ">>> Starting Postgres only"
$DOCKER_COMPOSE_CMD -f "$COMPOSE" up -d postgres

echo ">>> Waiting for Postgres healthcheck"
RETRIES=60
while true; do
  CID="$($DOCKER_COMPOSE_CMD -f "$COMPOSE" ps -q postgres || true)"
  if [[ -n "${CID:-}" ]]; then
    STATUS="$(docker inspect -f '{{.State.Health.Status}}' "$CID" 2>/dev/null || true)"
    if [[ "$STATUS" == "healthy" ]]; then
      echo "Postgres is healthy."
      break
    fi
  fi
  ((RETRIES--))
  if [[ $RETRIES -le 0 ]]; then
    echo "ERROR: Postgres did not become healthy."
    $DOCKER_COMPOSE_CMD -f "$COMPOSE" logs --no-color postgres || true
    exit 1
  fi
  sleep 2
done

if [[ "$MODE" == "postgres" ]]; then
  echo "=== DONE (postgres only) ==="
  exit 0
fi

###############################################################################
# Schema setup
###############################################################################
echo ">>> Running Temporal SQL schema setup (main + visibility)"
docker ps --filter "ancestor=temporalio/admin-tools:${TEMPORAL_ADMINTOOLS_TAG}" -q | xargs -r docker rm -f || true

nc -z 127.0.0.1 5432 || { echo "ERROR: Postgres not reachable on 127.0.0.1:5432"; exit 1; }

POST_CID="$($DOCKER_COMPOSE_CMD -f "$COMPOSE" ps -q postgres)"
docker exec "$POST_CID" psql -U temporal -tc "SELECT 1 FROM pg_database WHERE datname='temporal_visibility';" | grep -q 1 || \
  docker exec "$POST_CID" psql -U temporal -c "CREATE DATABASE temporal_visibility;"

timeout 180s docker run --rm --network host --entrypoint temporal-sql-tool "temporalio/admin-tools:${TEMPORAL_ADMINTOOLS_TAG}" \
  --ep 127.0.0.1 --port 5432 --user temporal --password temporal --database temporal --pl postgres12 -version 0.0 setup-schema

timeout 180s docker run --rm --network host --entrypoint temporal-sql-tool "temporalio/admin-tools:${TEMPORAL_ADMINTOOLS_TAG}" \
  --ep 127.0.0.1 --port 5432 --user temporal --password temporal --database temporal_visibility --pl postgres12 -version 0.0 setup-schema

###############################################################################
# Bring up upstreams first, wait, then start caddy
###############################################################################
echo ">>> Starting Temporal UI + Prometheus + Grafana (without caddy)"
$DOCKER_COMPOSE_CMD -f "$COMPOSE" up -d temporal temporal-web prometheus grafana

echo ">>> Waiting for compose network ${NET} to exist"
for _ in $(seq 1 30); do
  if docker network inspect "${NET}" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done
docker network inspect "${NET}" >/dev/null 2>&1 || { echo "ERROR: network ${NET} not found"; exit 1; }

wait_for_http_on_network "temporal-web" "http://temporal-web:8080/"
wait_for_http_on_network "prometheus"   "http://prometheus:9090/prometheus/-/ready"
wait_for_http_on_network "grafana"      "http://grafana:3000/api/health"

echo ">>> Starting Caddy (after upstreams are ready)"
$DOCKER_COMPOSE_CMD -f "$COMPOSE" up -d caddy
$DOCKER_COMPOSE_CMD -f "$COMPOSE" restart caddy || true

sleep 2

echo "=== STACK LAUNCHED ==="
echo "Temporal Web (HTTPS via Caddy): https://${VM_IP}:8088/"
echo "Grafana (via Caddy):           https://${VM_IP}:8088/grafana/"
echo "Prometheus (via Caddy):        https://${VM_IP}:8088/prometheus/"
echo "Temporal UI direct (HTTP):     http://${VM_IP}:8080"
echo "Grafana direct (HTTP):         http://${VM_IP}:3000"
echo "Prometheus direct (HTTP):      http://${VM_IP}:9090/prometheus"
echo "CA Cert (host file):           ${CA_EXPORT}"
echo "=== DONE ==="

