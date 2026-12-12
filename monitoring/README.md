# Práctica 3: monitoreo, alertas y auditoría

Prometheus, Grafana y Alertmanager vigilan el cluster; las alertas llegan como correo a Mailpit
(un servidor de correo falso con bandeja web), y la auditoría se arma con `MONITOR`, `ACL LOG`
y el log de Redis.

| Fase | Qué se hace | Dónde se ve |
|---|---|---|
| 1. Monitoreo | Exporters en cada nodo + Prometheus y Grafana en nodo1 | Grafana `:3000` |
| 2. Alertas | Se provoca cada alerta (servicio caído, réplica atrasada, memoria, disco, CPU…) | Prometheus `:9090/alerts` y Mailpit `:8025` |
| 3. Auditoría | Logins, lecturas, cambios y accesos denegados sobre datos "sensibles" | Archivos `~/audit-*.txt` en nodo1 |

## Requisitos

- **Haber hecho la práctica 2** ([`practicas/replica-backup-migracion.md`](../practicas/replica-backup-migracion.md)):
  el cluster debe estar en **nodo2 (.12), nodo3 (.13) y nodo4 (.14)**, con 7000 = master y 7001 = réplica en anillo.
  **nodo1 (.11)** ya no es parte del cluster y aquí se usa como VM de monitoreo.
- Docker corre en nodo1 con 4 contenedores; con 1 GB de RAM puede quedarse corto. Si pasa, sube nodo1 a
  `vb.memory = 2048` en el `Vagrantfile` y haz `vagrant reload nodo1`.

## Antes de empezar

En cada terminal que abras dentro de una VM, exporta la clave una vez. Los comandos de esta guía
usan las dos variables:

```bash
export REDIS_PASS='tu_password'          # la misma de tu .env
export REDISCLI_AUTH="$REDIS_PASS"       # redis-cli la toma de aquí
```

Cada bloque dice dónde se ejecuta: **tu máquina** (fuera de las VMs, en la carpeta del repo) o
**nodoN** (dentro de esa VM, con `vagrant ssh nodoN`). La carpeta del repo está en `/vagrant`
dentro de las VMs.

---

## Fase 1 – Monitoreo

**1. Exporters en los 3 nodos del cluster.** En **nodo2, nodo3 y nodo4** (uno por uno):
```bash
sudo bash /vagrant/monitoring/install_exporters.sh     # debe imprimir redis_up=1 por instancia
```

**2. Stack de monitoreo en nodo1.** Tu máquina:
```bash
vagrant up nodo1
vagrant ssh nodo1
```
nodo1:
```bash
sudo bash /vagrant/monitoring/setup_monitor.sh         # imprime las 4 URLs al terminar
```

**3. Verificar y armar los dashboards** (en el navegador de tu máquina):

1. Abre `http://192.168.56.11:9090/targets`: los **10 targets** deben estar **UP**
   (6 de redis, 3 de node y el propio Prometheus).
2. En Grafana (`http://192.168.56.11:3000`, usuario y clave `admin`/`admin`) ve a
   Dashboards → New → Import e importa:
   - **763**: Redis Dashboard for Prometheus Redis Exporter
   - **1860**: Node Exporter Full (CPU, RAM y disco por VM)
3. Genera carga para que las gráficas se muevan. En cualquier nodo del cluster:
   ```bash
   redis-benchmark -h 192.168.56.12 -p 7000 -a "$REDIS_PASS" --cluster -n 200000 -t set,get,incr,lpush -q
   ```
4. Para la captura, elige 4 gráficas o más: comandos/s (equivale a TPS), clientes conectados,
   memoria usada, hits/misses del keyspace y CPU por nodo.

---

## Fase 2 – Alertas

Las reglas están en `prometheus/alert.rules.yml`. Las ves en `:9090/alerts` (inactive → **pending** → **firing**). Alertmanager las manda como correo falso a `alerta@laboratorio.local`, y el correo aparece en **Mailpit, `:8025`**: esa es la captura del “email recibido”.

Antes, dale a cada instancia un `maxmemory` real, porque con 0 la alerta de memoria no aplica:
```bash
for h in 12 13 14; do for p in 7000 7001; do
  redis-cli -h 192.168.56.$h -p $p CONFIG SET maxmemory 256mb
done; done
```

| Alerta | Cómo simularla |
|---|---|
| **Servicio caído** (1 min) | En un nodo: `sudo systemctl stop redis-7001` (usa una réplica para no provocar failover). Como `Restart=no`, se queda abajo. Después: `systemctl start redis-7001`. |
| **Retraso de réplica** > 10 s (30 s) | Pausa una réplica sin matarla (ver bloque abajo). |
| **Conexiones** > 80% y > 500 (5 min / 1 min) | `CONFIG SET maxclients 600` en un master y luego `redis-benchmark -h IP -p 7000 -a "$REDIS_PASS" -c 520 -n 100000000 -t ping -q` durante unos 6 minutos. Al terminar, `CONFIG SET maxclients 10000`. |
| **Memoria Redis** > 80% | `used_memory_human` en `INFO memory` y luego `CONFIG SET maxmemory` a ~1.15 × ese valor. Después regresa a 256mb. |
| **Disco** < 15% libre (inmediato) | `df -h /` y luego `sudo fallocate -l <GB>G /data1/relleno` hasta dejar menos del 15% libre. Después: `rm /data1/relleno`. |
| **CPU** > 85% (10 min) | `sudo apt install -y stress-ng && stress-ng --cpu 1 --timeout 11m` (cada VM tiene 1 CPU). |

**Retraso de réplica**: pausamos el proceso de la réplica. El master deja de recibir sus ACK y el `lag` crece. Hay que subir antes `repl-timeout`, porque si no, a los 60 s el master corta la réplica y la métrica desaparece antes de que la alerta pase a firing.
```bash
# en el nodo que tiene la réplica 7001
read MH MP < <(redis-cli -p 7001 INFO replication | awk -F: '/master_host/{h=$2}/master_port/{p=$2}END{gsub("\r","",h);gsub("\r","",p);print h,p}')
redis-cli -h $MH -p $MP CONFIG SET repl-timeout 300
PID=$(systemctl show -p MainPID --value redis-7001)
sudo kill -STOP $PID; date; sleep 90; sudo kill -CONT $PID; date
redis-cli -h $MH -p $MP CONFIG SET repl-timeout 60
```
Mientras está pausada, el cluster marca la réplica como `fail`, pero no hay failover porque es réplica. Al reanudarla se recupera sola. Para el entregable, anota en la explicación la hora de inicio y de fin.

---

## Fase 3 – Auditoría (Redis OSS)

Redis OSS no trae auditoría como pgAudit. La armamos con tres fuentes:

| Fuente | Qué registra |
|---|---|
| `MONITOR` | Cada comando de datos con timestamp e `ip:puerto` de origen. **No muestra comandos administrativos (CONFIG, ACL, …) por diseño.** |
| `ACL LOG` | Logins fallidos (`reason=auth`) y accesos denegados (`reason=key` / `command`), con usuario y `client-info addr=`. |
| Log del servidor con `loglevel verbose` | `Accepted <ip>:<puerto>` en cada conexión (login), más eventos administrativos como BGSAVE o un failover. |

Buena práctica que mencionan los apuntes: el log de MONITOR se guarda en **nodo1**, fuera de los nodos de datos, para que alguien que comprometa un nodo Redis no pueda borrar sus huellas.

**Preparación** (desde cualquier nodo, con `REDISCLI_AUTH` exportado):
```bash
# las ACL son POR INSTANCIA en Redis Cluster: hay que crearlas en las 6
for h in 12 13 14; do for p in 7000 7001; do
  redis-cli -h 192.168.56.$h -p $p ACL SETUSER lector on '>lector123' '~publico:*' +@read +ping
  redis-cli -h 192.168.56.$h -p $p ACL LOG RESET
  redis-cli -h 192.168.56.$h -p $p CONFIG SET loglevel verbose
done; done

# datos "sensibles"; el hash tag {emp} los pone todos en el mismo slot y el mismo master
redis-cli -c -h 192.168.56.12 -p 7000 HSET empleado:{emp}:1 nombre Alice salario 50000 email alice@corp.local
#   → la salida dice "Redirected to slot [...] located at IP:PUERTO": ese es el master a auditar
#     (si no aparece "Redirected", el master es el mismo 192.168.56.12:7000)
redis-cli -c -h 192.168.56.12 -p 7000 HSET empleado:{emp}:2 nombre Bob salario 60000 email bob@corp.local
redis-cli -c -h 192.168.56.12 -p 7000 HSET empleado:{emp}:3 nombre Charlie salario 70000 email charlie@corp.local
```

**Captura.** Define el master que vas a auditar con la IP y el puerto que salieron en el
"Redirected to slot" de arriba. Hazlo en cada terminal que uses de aquí en adelante:
```bash
M=192.168.56.XX; MP=7000      # cámbialo por lo que te salió
```
nodo1 (deja esta terminal grabando):
```bash
redis-cli -h $M -p $MP MONITOR | tee ~/audit-monitor.log
```
En la VM del master (la que tiene la IP `$M`), otra terminal:
```bash
tail -f /logs/redis-$MP.log | grep -E 'Accepted|Background saving|failover'
```

**Pruebas**, desde una VM distinta a la del master (por ejemplo nodo3, o nodo2 si el master está
en nodo3), para que en la auditoría se vea otra IP de origen:
```bash
# 1. login exitoso
redis-cli -h $M -p $MP --user lector --pass lector123 PING
# 2. login fallido
redis-cli -h $M -p $MP --user default --pass malpassword PING        # WRONGPASS
# 3. lectura sensible
redis-cli -h $M -p $MP --pass "$REDIS_PASS" HGETALL empleado:{emp}:1
# 4. modificación / borrado
redis-cli -h $M -p $MP --pass "$REDIS_PASS" HSET empleado:{emp}:2 salario 65000
redis-cli -h $M -p $MP --pass "$REDIS_PASS" DEL empleado:{emp}:3
# 5. "cambio de esquema": no hay DDL; equivale a un campo nuevo + índice secundario
redis-cli -h $M -p $MP --pass "$REDIS_PASS" HSET empleado:{emp}:1 departamento TI
redis-cli -h $M -p $MP --pass "$REDIS_PASS" ZADD idx:{emp}:salario 50000 empleado:{emp}:1 65000 empleado:{emp}:2
# 6. comando administrativo (no sale en MONITOR; sí en el log del servidor y en commandstats)
redis-cli -h $M -p $MP --pass "$REDIS_PASS" BGSAVE
# 7. acceso sin permisos
redis-cli -h $M -p $MP --user lector --pass lector123 HGETALL empleado:{emp}:1   # NOPERM
```

**Evidencia:**
```bash
redis-cli -h $M -p $MP ACL LOG 10 | tee ~/audit-acl-log.txt   # entradas de auth (2) y key (7)
redis-cli -h $M -p $MP INFO commandstats | grep -E 'bgsave|config|acl'
# MONITOR usa timestamps unix; para verlos legibles:
awk '{ $1 = strftime("%F %T", int($1)) } 1' ~/audit-monitor.log
```
En Redis 7.0, `ACL LOG` da `age-seconds` en vez de fecha: la hora es el momento de consultarlo menos esa edad. La hora exacta del intento sale de la línea `Accepted` del log del servidor.

**Limpieza:**
```bash
for h in 12 13 14; do for p in 7000 7001; do
  redis-cli -h 192.168.56.$h -p $p ACL DELUSER lector
  redis-cli -h 192.168.56.$h -p $p CONFIG SET loglevel notice
done; done
```
