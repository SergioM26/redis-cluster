#!/usr/bin/env bash
# Sonda de disponibilidad: hace INCR 10 veces por segundo sobre una llave y reporta
# cada escritura fallida con su hora. Sirve para medir la inactividad real durante
# un failover o una migración. Ctrl+C imprime el total de OK y de errores.
#
# Uso (desde una VM que NO se vaya a apagar):
#   export REDISCLI_AUTH='tu_password'
#   ./sonda.sh                      # llave sonda:{ped} (slot 245, shard de nodo1)
#   LLAVE='sonda:{otra}' ./sonda.sh  # otra llave / otro shard
#
# Al terminar, comprueba que no se perdió nada:
#   redis-cli -c -h 159.54.145.209 -p 7000 GET 'sonda:{ped}'   # debe ser igual a OK
set -uo pipefail
: "${REDISCLI_AUTH:?Exporta REDISCLI_AUTH con la clave de Redis}"

ENTRADA="${ENTRADA:-159.54.145.209:7000}"   # nodo por el que entra el cliente (-c sigue MOVED/ASK)
LLAVE="${LLAVE:-sonda:{ped}}"

ok=0; err=0
trap 'echo; echo "== $(date +%T) OK=$ok ERRORES=$err"; exit' INT
while true; do
  r=$(redis-cli -c -h "${ENTRADA%:*}" -p "${ENTRADA#*:}" INCR "$LLAVE" 2>&1)
  if [[ "$r" =~ ^[0-9]+$ ]]; then
    ok=$((ok+1)); (( ok % 50 == 0 )) && echo "$(date +%T) ok=$ok valor=$r"
  else
    err=$((err+1)); echo "$(date +%T.%3N) ERROR: $r"
  fi
  sleep 0.1
done
