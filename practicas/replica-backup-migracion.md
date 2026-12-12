# Práctica 2: réplica, backup en caliente, PITR y migración

Tres fases sobre el cluster recién creado con `vagrant up`:

1. **Réplica**: comprobar que cada réplica va al día con su master y medir su atraso.
2. **Backup en caliente**: respaldar sin detener Redis, restaurar el respaldo y recuperar un borrado a un segundo exacto (PITR).
3. **Migración**: reemplazar nodo1 por nodo4 sin inactividad.

Al terminar, el cluster queda en nodo2, nodo3 y nodo4, y nodo1 queda libre para el monitoreo (práctica 3).

Resultados de referencia en el laboratorio: atraso de réplica < 1 s, backup de ≈ 4.5 MB tomado
a mitad de 1 millón de escrituras, PITR con precisión de 1 s y migración con 0 s de inactividad.

---

## Antes de empezar

- El cluster está creado y sano (sección "Comprobar que funciona" del [README](../README.md)).
- En cada terminal que abras dentro de una VM, exporta la clave una vez:

  ```bash
  export REDISCLI_AUTH='tu_password'     # la misma REDIS_PASS de tu .env
  ```

- Cada bloque dice dónde se ejecuta: **tu máquina** (fuera de las VMs, en la carpeta del repo) o **nodoN** (dentro de esa VM, con `vagrant ssh nodoN`).
- La replicación de Redis es **asíncrona**: el master confirma la escritura antes de mandarla a la réplica.

---

## Fase 1: réplica

### 1.1 Revisar la topología

**nodo1:**
```bash
redis-cli --cluster check 192.168.56.11:7000     # debe terminar en [OK] All 16384 slots covered
redis-cli -p 7000 CLUSTER NODES | sort -k2
```

Los tres `:7000` deben ser `master` y los tres `:7001` `slave`. Si una prueba de fallo anterior dejó
los roles cambiados (un `:7001` como master), regrésalos ejecutando el failover **en la réplica que
debería ser master**:

```bash
redis-cli -h <IP_del_7000_que_quedó_como_slave> -p 7000 CLUSTER FAILOVER
```

### 1.2 Medir el atraso con escrituras en curso

Abre **dos terminales en nodo1**.

**Terminal B** (monitoreo, arráncala primero):
```bash
while true; do /vagrant/scripts/fase1.sh; echo; sleep 1; done
```

**Terminal A** (carga):
```bash
redis-benchmark --cluster -h 192.168.56.11 -p 7000 -a "$REDISCLI_AUTH" -t set -n 200000 -r 100000 -q
```

**Qué debe salir:** mientras corre el benchmark, el `atraso` se queda en unos pocos KB y las llaves de
master y réplica suben a la par. Al terminar, `atraso=0` y las llaves son iguales en los 3 pares.
Detén el bucle con `Ctrl+C`.

> Si el atraso sale **negativo**, no es que la réplica vaya adelantada: el script consulta primero
> al master y milisegundos después a la réplica, que para entonces ya recibió más datos.

---

## Fase 2: backup en caliente, restauración y PITR

### 2.1 Backup en caliente

Cada master guarda solo sus slots, así que un backup completo del cluster son **3 archivos RDB**.
`redis-cli --rdb` le pide a cada master una copia por red; el master hace un *fork* y sigue
atendiendo escrituras mientras el proceso hijo genera el archivo.

**nodo1, terminal B:** prepara la carpeta y limpia los datos de prueba anteriores:
```bash
sudo mkdir -p /backup && sudo chown vagrant:vagrant /backup
for h in 11 12 13; do redis-cli -h 192.168.56.$h -p 7000 FLUSHALL; done
```

**nodo1, terminal A:** una carga larga (≈ 2 min):
```bash
redis-benchmark --cluster -h 192.168.56.11 -p 7000 -a "$REDISCLI_AUTH" -t set -n 1000000 -r 100000 -q
```

**nodo1, terminal B**, unos 10 s después, **con el benchmark todavía corriendo**:
```bash
/vagrant/scripts/backup_cluster.sh
```

**Qué debe salir:** una línea `OK` por master con su tamaño y `N keys read`. Cuando termine el
benchmark, compara con el total final:
```bash
for h in 11 12 13; do echo -n "192.168.56.$h:7000 "; redis-cli -h 192.168.56.$h -p 7000 DBSIZE; done
```
El backup debe tener **menos** llaves que el final (en el laboratorio: ~55 mil contra ~96 mil por shard).
Eso prueba que se tomó a mitad de las escrituras, y `redis-check-rdb` confirma que no se corrompió.

### 2.2 Restaurar en un nodo auxiliar

Se restaura en una instancia temporal (puerto 7100) fuera del cluster, sin tocar producción.

**nodo1:**
```bash
F=$(ls -t /backup/*-192.168.56.11-7000.rdb | head -1)   # el RDB más reciente del master de nodo1
echo "$F"

mkdir -p /tmp/restore && cp "$F" /tmp/restore/dump.rdb
redis-server --port 7100 --dir /tmp/restore --dbfilename dump.rdb \
  --appendonly no --requirepass "$REDISCLI_AUTH" \
  --daemonize yes --logfile /tmp/restore/restore.log
sleep 2
grep -E 'Done loading|DB loaded' /tmp/restore/restore.log
redis-cli -p 7100 DBSIZE                           # = las "keys read" de ese archivo
redis-cli -p 7100 SHUTDOWN NOSAVE                  # apagar la instancia temporal
```

### 2.3 PITR: deshacer un borrado masivo

Un backup te regresa al momento en que lo tomaste. El PITR te regresa **al segundo que elijas**,
usando el AOF (el log donde Redis anota cada escritura) con marcas de tiempo.

Los pedidos usan la etiqueta `{ped}`: todas sus llaves caen en el **slot 245**, que es del master
192.168.56.11:7000, cuya réplica es 192.168.56.12:7001. Así todo pasa en un solo shard.

**nodo1** — preparar, insertar datos y marcar el punto seguro:
```bash
redis-cli -p 7000 CLUSTER KEYSLOT 'pedido:{ped}:1'          # 245
redis-cli -p 7000 CONFIG SET aof-timestamp-enabled yes      # el AOF guarda líneas #TS:<epoch>
redis-cli -p 7000 BGREWRITEAOF                              # deja el incr.aof vacío para esta prueba
sleep 3; sudo ls -l /data1/7000/appendonlydir/

F=$(date +%F)
for i in $(seq 1 10000); do
  echo "HSET pedido:{ped}:$i id $i fecha $F total $((RANDOM % 1000))"
done | redis-cli -p 7000 > /dev/null
redis-cli -p 7000 --scan --pattern 'pedido:{ped}:*' | wc -l    # 10000

sleep 2; T_OK=$(date +%s); echo "PUNTO SEGURO: $T_OK"; sleep 2  # ANOTA ESTE NÚMERO
```

**nodo1** — el "error humano":
```bash
redis-cli -p 7000 --scan --pattern 'pedido:{ped}:*' | xargs redis-cli -p 7000 DEL
redis-cli -h 192.168.56.12 -p 7001 --scan --pattern 'pedido:{ped}:*' | wc -l   # 0: la réplica también los perdió
```

**Detener el shard: primero la réplica, luego el master.** Si se detiene solo el master, su réplica
(que también tiene el borrado) se vuelve master y sobrescribe la restauración.

Tu máquina:
```bash
vagrant ssh nodo2 -c "sudo systemctl stop redis-7001"
```
nodo1:
```bash
sudo systemctl stop redis-7000          # desde aquí el cluster está en fail: empieza la inactividad
```

**nodo1** — respaldar el AOF y recortarlo en el punto seguro:
```bash
sudo cp -a /data1/7000/appendonlydir /backup/appendonlydir-antes-pitr
AOF=$(ls /data1/7000/appendonlydir/*.incr.aof | tail -1)
sudo grep -a '^#TS' "$AOF"                          # marcas de tiempo del archivo
sudo redis-check-aof --truncate-to-timestamp $T_OK "$AOF"
sudo grep -a -c '^DEL' "$AOF"                       # 0: el borrado ya no está
```

**Arrancar y verificar.** nodo1:
```bash
sudo systemctl start redis-7000
sleep 3
redis-cli -p 7000 --scan --pattern 'pedido:{ped}:*' | wc -l    # 10000
redis-cli -p 7000 CLUSTER INFO | head -1                       # cluster_state:ok
```
Tu máquina (la réplica se resincroniza sola con los datos corregidos):
```bash
vagrant ssh nodo2 -c "sudo systemctl start redis-7001"
```

> Si algo sale mal, la copia intacta del AOF está en `/backup/appendonlydir-antes-pitr`.

---

## Fase 3: migración de nodo1 a nodo4 sin inactividad

**Estrategia: réplica + promoción.** nodo4 entra como réplica del master de nodo1, recibe una copia
completa y toma los slots con `CLUSTER FAILOVER`. Ese failover es **coordinado**: el master viejo
pausa a los clientes, la réplica alcanza su offset y solo entonces cambia de rol, así que no se pierde
ninguna escritura. No es lo mismo que un failover por caída, que tarda ~5-10 s y puede perder las
últimas escrituras.

### 3.1 Levantar nodo4

Tu máquina:
```bash
vagrant up nodo4
```
Queda con Redis instalado pero fuera del cluster.

### 3.2 Arrancar la sonda

La sonda escribe 10 veces por segundo en `sonda:{ped}` (el shard que se migra) y solo imprime algo
cuando una escritura falla. Va en **nodo2**, porque nodo1 se apaga al final.

**nodo2, terminal A:**
```bash
export REDISCLI_AUTH='tu_password'
redis-cli -c -h 192.168.56.12 -p 7000 DEL 'sonda:{ped}'
/vagrant/scripts/sonda.sh
```

### 3.3 Migrar

**nodo2, terminal B:**
```bash
export REDISCLI_AUTH='tu_password'
ID_M1=$(redis-cli -h 192.168.56.11 -p 7000 CLUSTER MYID | tr -d '\r')   # master viejo
ID_R1=$(redis-cli -h 192.168.56.11 -p 7001 CLUSTER MYID | tr -d '\r')   # réplica vieja
ID_M3=$(redis-cli -h 192.168.56.13 -p 7000 CLUSTER MYID | tr -d '\r')   # master de nodo3
echo "M1=$ID_M1 R1=$ID_R1 M3=$ID_M3"      # ninguno debe salir vacío

# 1. nodo4:7000 como réplica del master de nodo1
redis-cli --cluster add-node 192.168.56.14:7000 192.168.56.12:7000 --cluster-slave --cluster-master-id $ID_M1

# 2. Esperar la sincronización (repetir hasta ver up y 0)
redis-cli -h 192.168.56.14 -p 7000 INFO replication | grep -E 'master_link_status|master_sync_in_progress'

# 3. El corte: promover nodo4:7000
redis-cli -h 192.168.56.14 -p 7000 CLUSTER FAILOVER
sleep 3
redis-cli -p 7000 CLUSTER NODES | sort -k2     # 14:7000 master con 0-5460; 11:7000 y 12:7001 lo replican

# 4. nodo4:7001 como réplica de nodo3 (en lugar de 192.168.56.11:7001)
redis-cli --cluster add-node 192.168.56.14:7001 192.168.56.12:7000 --cluster-slave --cluster-master-id $ID_M3

# 5. Sacar a nodo1 del cluster
redis-cli --cluster del-node 192.168.56.12:7000 $ID_M1
redis-cli --cluster del-node 192.168.56.12:7000 $ID_R1
redis-cli --cluster check 192.168.56.12:7000   # [OK] All 16384 slots covered
```

> Si `add-node` responde `[ERR] Node ... is not empty`, es que ya lo habías unido antes:
> la primera vez sí funcionó. Solo espera la sincronización del paso 2.

Tu máquina:
```bash
vagrant halt nodo1
```

### 3.4 Verificar

**nodo2, terminal A:** detén la sonda con `Ctrl+C`; imprime `OK=<n> ERRORES=<n>`. Luego:
```bash
redis-cli -c -h 192.168.56.12 -p 7000 GET 'sonda:{ped}'      # debe ser igual al OK de la sonda
redis-cli --cluster info 192.168.56.12:7000                 # 3 masters, ninguno en .11
redis-cli -h 192.168.56.12 -p 7000 CLUSTER INFO | head -1   # cluster_state:ok
```

- **Inactividad** = tiempo entre el primer y el último `ERROR` de la sonda (0 s si no hubo ninguno).
- **Sin pérdida de datos** = el valor de `sonda:{ped}` es igual al número de `OK`.

**Rollback:** hasta antes del paso 5, el master viejo sigue como réplica sincronizada de nodo4;
`redis-cli -h 192.168.56.11 -p 7000 CLUSTER FAILOVER` lo regresa sin pérdida.

---

## Estado final y cómo volver a empezar

| VM | 7000 | 7001 |
|---|---|---|
| nodo1 | fuera del cluster (apagada) | fuera del cluster |
| nodo2 | master, slots 5461-10922 | réplica de nodo4 |
| nodo3 | master, slots 10923-16383 | réplica de nodo2 |
| nodo4 | master, slots 0-5460 | réplica de nodo3 |

Desde aquí sigue la práctica 3 ([`monitoring/README.md`](../monitoring/README.md)), que usa nodo1 como VM de monitoreo.

Para regresar al cluster original de 3 VMs (borra todos los datos), desde tu máquina:
```bash
vagrant destroy -f && vagrant up
```
