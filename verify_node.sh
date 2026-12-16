#!/usr/bin/env bash
# Verifica un nodo del cluster en OCI. No cambia nada.
#   read -s REDISCLI_AUTH; export REDISCLI_AUTH
#   bash verify_node.sh
set -uo pipefail
: "${REDISCLI_AUTH:?Exporta REDISCLI_AUTH con la clave de Redis}"
PORTS="${PORTS:-7000 7001}"

ok()   { printf '  [OK]    %s\n' "$1"; }
mal()  { printf '  [FALLA] %s\n' "$1"; FALLAS=$((FALLAS+1)); }
FALLAS=0

echo "== $(hostname) ($(hostname -I | awk '{print $1}'))"
for p in $PORTS; do
  [ "$(systemctl is-enabled redis-$p 2>/dev/null)" = enabled ] && ok "redis-$p habilitado al arranque" || mal "redis-$p no está enabled"
  [ "$(systemctl is-active  redis-$p 2>/dev/null)" = active  ] && ok "redis-$p activo"                || mal "redis-$p no está activo"
  [ "$(systemctl show -p Restart --value redis-$p)" = always ] && ok "redis-$p con Restart=always"   || mal "redis-$p sin Restart=always (¿falta daemon-reload?)"
  sudo ss -tln | grep -q ":$p "          && ok "escucha en :$p"           || mal "no escucha en :$p"
  sudo ss -tln | grep -q ":$((p+10000)) " && ok "bus en :$((p+10000))"    || mal "no escucha en :$((p+10000))"
  role=$(redis-cli -p "$p" INFO replication | tr -d '\r' | awk -F: '$1=="role"{print $2}')
  link=$(redis-cli -p "$p" INFO replication | tr -d '\r' | awk -F: '$1=="master_link_status"{print $2}')
  echo "          $p: role=$role${link:+ master_link_status=$link}"
done

state=$(redis-cli -p 7000 CLUSTER INFO | tr -d '\r' | awk -F: '$1=="cluster_state"{print $2}')
[ "$state" = ok ] && ok "cluster_state:ok" || mal "cluster_state:$state"
redis-cli --cluster check 127.0.0.1:7000 | grep -q 'All 16384 slots covered' \
  && ok "16384 slots cubiertos" || mal "faltan slots por cubrir"

# Ningún VM debe tener dos masters: si cae, el cluster se queda sin mayoría
myip=$(redis-cli -p 7000 CLUSTER NODES | awk '$3 ~ /myself/ {split($2,a,":"); print a[1]}')
masters_aqui=$(redis-cli -p 7000 CLUSTER NODES \
  | awk -v ip="$myip" '$3 ~ /master/ && $3 !~ /fail/ {split($2,a,":"); if (a[1]==ip) n++} END{print n+0}')
[ "$masters_aqui" -le 1 ] && ok "esta VM tiene $masters_aqui master" || mal "esta VM tiene $masters_aqui masters: rebalancear con CLUSTER FAILOVER"

for w in 9121 9122 9100; do
  curl -s --max-time 2 "localhost:$w/metrics" >/dev/null && ok "exporter :$w responde" || echo "  [--]    exporter :$w no responde (opcional)"
done

echo
[ "$FALLAS" -eq 0 ] && echo "Nodo OK" || echo "$FALLAS falla(s)"
exit "$FALLAS"
