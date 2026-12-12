#!/usr/bin/env bash
# Corre en cada nodo del cluster (nodo2, nodo3, nodo4) como root:
#   sudo bash /vagrant/monitoring/install_exporters.sh
# Instala node_exporter (:9100) y un redis_exporter por instancia (7000 -> :9121, 7001 -> :9122).
set -euo pipefail

PORTS="${PORTS:-7000 7001}"
SUBNET="192.168.56.0/24"
EXPORTER_VERSION="${EXPORTER_VERSION:-v1.62.0}"   # solo se usa si apt no tiene el paquete

if [[ -z "${REDIS_PASS:-}" && -f /vagrant/.env ]]; then set -a; source /vagrant/.env; set +a; fi
: "${REDIS_PASS:?Define REDIS_PASS o ten /vagrant/.env}"

apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq prometheus-node-exporter

# redis_exporter: paquete de Debian; si no existe, binario oficial de GitHub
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
  ufw allow from "$SUBNET" to any port "$web" proto tcp >/dev/null
done
ufw allow from "$SUBNET" to any port 9100 proto tcp >/dev/null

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
