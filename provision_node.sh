#!/usr/bin/env bash
set -euo pipefail

IP="$1"; shift
PORTS=("$@")
: "${REDIS_PASS:?Define REDIS_PASS}"

CLUSTER_IPS=("129.80.142.192" "159.54.145.209" "159.54.137.191")
CONF_DIR=/etc/redis/cluster
DATA_BASE=/data1
LOG_DIR=/logs

export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y redis-server iptables-persistent

systemctl disable --now redis-server || true
REDIS_BIN="$(command -v redis-server)"

sysctl -w vm.overcommit_memory=1
echo 'vm.overcommit_memory = 1' > /etc/sysctl.d/99-redis.conf

mkdir -p "$CONF_DIR" "$LOG_DIR"
chown redis:redis "$CONF_DIR" "$LOG_DIR"

for p in "${PORTS[@]}"; do
  echo "==> Instancia $p en $IP"
  mkdir -p "$DATA_BASE/$p"
  chown redis:redis "$DATA_BASE/$p"

  cat > "$CONF_DIR/redis-$p.conf" <<CONF
port $p
bind 0.0.0.0
protected-mode yes
daemonize no
supervised systemd

# Cluster
cluster-enabled yes
cluster-config-file nodes-$p.conf
cluster-node-timeout 5000
cluster-announce-ip $IP

# Persistencia
dir $DATA_BASE/$p
appendonly yes

# Logs
logfile $LOG_DIR/redis-$p.log

# Autenticacion
requirepass $REDIS_PASS
masterauth $REDIS_PASS
CONF
  chown redis:redis "$CONF_DIR/redis-$p.conf"
  chmod 640 "$CONF_DIR/redis-$p.conf"

  cat > "/etc/systemd/system/redis-$p.service" <<UNIT
[Unit]
Description=Redis Cluster node $p
After=network.target

[Service]
Type=notify
User=redis
Group=redis
ExecStart=$REDIS_BIN $CONF_DIR/redis-$p.conf --supervised systemd
Restart=always
RestartSec=1
LimitNOFILE=65535
ProtectSystem=off
ProtectHome=off

[Install]
WantedBy=multi-user.target
UNIT
done

# Reglas iptables para Ubuntu en OCI
for remote_ip in "${CLUSTER_IPS[@]}"; do
  for p in "${PORTS[@]}"; do
    iptables -I INPUT 6 -s "$remote_ip/32" -m state --state NEW -p tcp --dport "$p" -j ACCEPT
    iptables -I INPUT 6 -s "$remote_ip/32" -m state --state NEW -p tcp --dport "$((p + 10000))" -j ACCEPT
  done
done
netfilter-persistent save

systemctl daemon-reload
for p in "${PORTS[@]}"; do
  systemctl enable --now "redis-$p"
done

echo "==> Instancias activas en $IP:"
for p in "${PORTS[@]}"; do
  printf "  %s -> " "$p"; systemctl is-active "redis-$p"
done
