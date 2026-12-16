#!/usr/bin/env bash
# Corre en CADA nodo del cluster (nodo1, nodo-cluster-1 y nodo-cluster-2) como root,
# desde la carpeta del kit:
#   set -a; source .env; set +a
#   sudo -E bash monitoring/install_exporters.sh
# Instala node_exporter (:9100) y un redis_exporter por instancia (7000 -> :9121, 7001 -> :9122)
# y abre esos puertos en iptables solo para la IP de la VM de monitoreo (MONITOR_IP).
set -euo pipefail

PORTS="${PORTS:-7000 7001}"
MONITOR_IP="${MONITOR_IP:-129.80.142.192}"        # nodo1 corre Prometheus
EXPORTER_VERSION="${EXPORTER_VERSION:-v1.62.0}"   # solo se usa si apt no tiene el paquete

KIT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
if [[ -z "${REDIS_PASS:-}" && -f "$KIT_DIR/.env" ]]; then set -a; source "$KIT_DIR/.env"; set +a; fi
: "${REDIS_PASS:?Define REDIS_PASS en .env}"

apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq prometheus-node-exporter

# redis_exporter: paquete de la distro; si no existe, binario oficial de GitHub
if DEBIAN_FRONTEND=noninteractive apt-get install -y -qq prometheus-redis-exporter; then
  BIN=/usr/bin/prometheus-redis-exporter
  systemctl disable --now prometheus-redis-exporter 2>/dev/null || true   # el del paquete apunta a 6379
else
  arch=$(dpkg --print-architecture)   # amd64 / arm64
  tmp=$(mktemp -d)
  curl -fsSL "https://github.com/oliver006/redis_exporter/releases/download/${EXPORTER_VERSION}/redis_exporter-${EXPORTER_VERSION}.linux-${arch}.tar.gz" | tar xz -C "$tmp"
  install -m 755 "$tmp"/redis_exporter-*/redis_exporter /usr/local/bin/redis_exporter
  BIN=/usr/local/bin/redis_exporter
  id prometheus &>/dev/null || useradd --system --no-create-home --shell /usr/sbin/nologin prometheus
fi

# La contraseña va en un archivo solo-root, no en la línea de comandos (no aparece en ps)
install -d -m 750 /etc/redis-exporter
( umask 077; printf 'REDIS_PASSWORD=%s\n' "$REDIS_PASS" > /etc/redis-exporter/auth.env )

for p in $PORTS; do
  web=$((p + 2121))   # 7000 -> 9121, 7001 -> 9122
  cat > /etc/systemd/system/redis-exporter-$p.service <<EOF
[Unit]
Description=redis_exporter para redis-$p
After=network-online.target

[Service]
EnvironmentFile=/etc/redis-exporter/auth.env
ExecStart=$BIN -redis.addr=redis://127.0.0.1:$p -web.listen-address=:$web
User=prometheus
Restart=always

[Install]
WantedBy=multi-user.target
EOF
  # OCI: el puerto también debe estar abierto en la security list
  iptables -C INPUT -s "$MONITOR_IP/32" -p tcp --dport "$web" -j ACCEPT 2>/dev/null \
    || iptables -I INPUT 6 -s "$MONITOR_IP/32" -p tcp --dport "$web" -j ACCEPT
done
iptables -C INPUT -s "$MONITOR_IP/32" -p tcp --dport 9100 -j ACCEPT 2>/dev/null \
  || iptables -I INPUT 6 -s "$MONITOR_IP/32" -p tcp --dport 9100 -j ACCEPT
netfilter-persistent save

systemctl daemon-reload
for p in $PORTS; do systemctl enable --now "redis-exporter-$p"; done
systemctl enable --now prometheus-node-exporter

sleep 2
for p in $PORTS; do
  web=$((p + 2121))
  printf 'redis-%s -> :%s  redis_up=%s\n' "$p" "$web" \
    "$(curl -s localhost:$web/metrics | awk '/^redis_up /{print $2}')"
done
printf 'node_exporter -> :9100  %s métricas\n' "$(curl -s localhost:9100/metrics | grep -vc '^#')"
