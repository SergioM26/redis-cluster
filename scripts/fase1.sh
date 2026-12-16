#!/usr/bin/env bash
# Compara cada master con su réplica: offset de replicación (atraso en bytes) y número de llaves.
# Uso (dentro de cualquier VM):
#   export REDISCLI_AUTH='tu_password'
#   while true; do ./fase1.sh; echo; sleep 1; done
# PARES sigue la topología en anillo inicial (master>réplica). Si hubo failovers,
# ajústalo según `redis-cli -p 7000 CLUSTER NODES`.
set -uo pipefail
: "${REDISCLI_AUTH:?Exporta REDISCLI_AUTH con la clave de Redis}"

PARES="${PARES:-129.80.142.192:7000>159.54.145.209:7001 159.54.145.209:7000>159.54.137.191:7001 159.54.137.191:7000>129.80.142.192:7001}"

cli() { redis-cli -h "${1%:*}" -p "${1#*:}" "${@:2}" | tr -d '\r'; }

date +%T
for p in $PARES; do
  m=${p%>*}; r=${p#*>}
  mo=$(cli "$m" INFO replication | awk -F: '/^master_repl_offset/{print $2}')
  ro=$(cli "$r" INFO replication | awk -F: '/^slave_repl_offset/{print $2}')
  echo "$m -> $r | offset M=$mo R=$ro atraso=$((mo-ro)) bytes | llaves M=$(cli "$m" DBSIZE) R=$(cli "$r" DBSIZE)"
done
