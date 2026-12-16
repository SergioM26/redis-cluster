#!/usr/bin/env bash
# Respaldo en caliente de todos los shards + verificación de integridad.
# Descubre los masters actuales desde el cluster (sigue funcionando después de un failover),
# baja un RDB de cada uno con `redis-cli --rdb` y lo valida con redis-check-rdb.
#
# Uso:
#   export REDISCLI_AUTH='tu_password'
#   ./backup_cluster.sh
# Variables opcionales:
#   SEED=159.54.145.209:7000   nodo para consultar la topología
#   DEST=/backup              carpeta local de respaldos
#   RETENCION_DIAS=7          borra RDB más viejos que esto
#   REMOTO=usuario@host:/ruta copia los respaldos con rsync (vacío = no copia)
# Cron sugerido (cada hora): 0 * * * * REDISCLI_AUTH=... /ruta/backup_cluster.sh
set -euo pipefail
: "${REDISCLI_AUTH:?Exporta REDISCLI_AUTH con la clave de Redis}"

SEED="${SEED:-159.54.145.209:7000}"
DEST="${DEST:-/backup}"
RETENCION_DIAS="${RETENCION_DIAS:-7}"
REMOTO="${REMOTO:-}"
TS=$(date +%Y%m%d-%H%M%S)

mkdir -p "$DEST"

MASTERS=$(redis-cli -h "${SEED%:*}" -p "${SEED#*:}" CLUSTER NODES | tr -d '\r' \
  | awk '$3 ~ /master/ && $3 !~ /fail/ {split($2,a,"@"); print a[1]}')
[ -n "$MASTERS" ] || { echo "No se encontraron masters desde $SEED"; exit 1; }

echo "== Backup $TS"
for m in $MASTERS; do
  f="$DEST/$TS-${m/:/-}.rdb"
  redis-cli -h "${m%:*}" -p "${m#*:}" --rdb "$f" >/dev/null
  if redis-check-rdb "$f" | grep -q 'looks OK'; then
    echo "OK  $f  ($(du -h "$f" | cut -f1), $(redis-check-rdb "$f" | grep -o '[0-9]* keys read'))"
  else
    echo "FALLO verificación: $f"; exit 1
  fi
done

find "$DEST" -name '*.rdb' -mtime +"$RETENCION_DIAS" -delete
[ -n "$REMOTO" ] && rsync -a "$DEST/" "$REMOTO" && echo "Copiado a $REMOTO"
echo "== Listo"
