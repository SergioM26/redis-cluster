#!/usr/bin/env bash
# Corre en nodo1 (192.168.56.11) como root, que ya no es parte del cluster:
#   sudo bash /vagrant/monitoring/setup_monitor.sh
set -euo pipefail
cd "$(dirname "$0")"

# nodo1 ya salió del cluster; nos aseguramos de que sus Redis no arranquen
systemctl disable --now redis-7000 redis-7001 2>/dev/null || true

apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq docker.io docker-compose

# Grafana, Prometheus, Alertmanager y Mailpit accesibles desde el host (192.168.56.1)
for port in 3000 9090 9093 8025; do
  ufw allow from 192.168.56.0/24 to any port "$port" proto tcp >/dev/null 2>&1 || true
done

docker-compose up -d
docker-compose ps
echo
echo "Grafana      http://192.168.56.11:3000  (admin/admin)"
echo "Prometheus   http://192.168.56.11:9090/targets"
echo "Alertmanager http://192.168.56.11:9093"
echo "Correo falso http://192.168.56.11:8025"
