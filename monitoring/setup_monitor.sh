#!/usr/bin/env bash
# Corre SOLO en nodo1 (129.80.142.192), que además de ser nodo del cluster hospeda el monitoreo:
#   set -a; source .env; set +a
#   sudo -E bash monitoring/setup_monitor.sh
# Levanta Prometheus, Alertmanager, Grafana y Mailpit con Docker.
# Importante: NO detiene los Redis de nodo1 (en OCI nodo1 sigue siendo parte del cluster).
set -euo pipefail
cd "$(dirname "$0")"

KIT_DIR="$(cd .. && pwd)"
if [[ -z "${GRAFANA_ADMIN_PASSWORD:-}" && -f "$KIT_DIR/.env" ]]; then set -a; source "$KIT_DIR/.env"; set +a; fi
: "${GRAFANA_ADMIN_PASSWORD:?Define GRAFANA_ADMIN_PASSWORD en .env}"
export GRAFANA_ADMIN_PASSWORD

apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq docker.io docker-compose-v2 || \
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq docker.io docker-compose

# Las páginas web (3000, 9090, 9093, 8025) NO se abren aquí: ábrelas a mano en iptables y en la
# security list solo para la IP desde la que vas a entrar (ver README, paso 6).

docker compose up -d
docker compose ps
echo
echo "Grafana      http://129.80.142.192:3000  (usuario admin, clave = GRAFANA_ADMIN_PASSWORD)"
echo "Prometheus   http://129.80.142.192:9090/targets"
echo "Alertmanager http://129.80.142.192:9093"
echo "Correo falso http://129.80.142.192:8025"
