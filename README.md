# Kit de despliegue Redis Cluster en OCI · Equipo E

Kit de la Unidad 2 adaptado de Vagrant/Debian a 3 instancias Ubuntu en Oracle Cloud (OCI).
Automatiza la instalación de cada nodo, la creación del cluster, los exporters, el stack de
monitoreo y los respaldos. **La infraestructura de OCI y la red se preparan a mano** (ver
[Lo que el kit no automatiza](#lo-que-el-kit-no-automatiza)).

## Topología

| VM (hostname) | IP pública | Región | 7000 | 7001 |
|---|---|---|---|---|
| nodo1 (`nodo1`) | 129.80.142.192 | us-ashburn-1 | master, slots 0–5460 | réplica de nodo-cluster-2:7000 |
| nodo-cluster-1 (`cluster-dba`) | 159.54.145.209 | mx-queretaro-1 | master, slots 5461–10922 | réplica de nodo1:7000 |
| nodo-cluster-2 (`nodo-cluster-2`) | 159.54.137.191 | mx-queretaro-1 | master, slots 10923–16383 | réplica de nodo-cluster-1:7000 |

Las 3 VMs son VM.Standard.E2.1.Micro (2 vCPU, 1 GB) con Ubuntu 26.04 y Redis 8.0.5. Están en dos
cuentas de OCI, así que se comunican por **IP pública** (`cluster-announce-ip`). nodo1 además corre
el monitoreo (Prometheus, Grafana, Alertmanager y Mailpit en Docker).

## Contenido

| Archivo | Qué hace | Dónde se corre |
|---|---|---|
| `.env.example` | Plantilla de claves (`REDIS_PASS`, `GRAFANA_ADMIN_PASSWORD`) e IP de monitoreo | se copia a `.env` en cada nodo |
| `provision_node.sh` | Instala Redis, crea `redis-7000` y `redis-7001` (config, datos, logs, unit systemd con `Restart=always`) y abre los puertos del cluster en iptables para las 3 IPs | cada nodo |
| `create_cluster.sh` | Forma el cluster en anillo (3 masters + 3 réplicas). Idempotente: si ya existe, no hace nada | un nodo, una vez |
| `verify_node.sh` | Revisa servicios, puertos, rol, estado del cluster, que la VM no tenga 2 masters y los exporters. No cambia nada | cualquier nodo |
| `scripts/backup_cluster.sh` | Respaldo en caliente: un `.rdb` por master en `/backup`, verificado con `redis-check-rdb` | cualquier nodo |
| `scripts/sonda.sh` | Escribe 10 veces por segundo y reporta cada falla: mide la inactividad en un failover | un nodo que no se vaya a apagar |
| `scripts/fase1.sh` | Compara offset y llaves de cada master con su réplica | cualquier nodo |
| `monitoring/install_exporters.sh` | node_exporter (:9100) y un redis_exporter por instancia (:9121, :9122) | cada nodo |
| `monitoring/setup_monitor.sh` + `docker-compose.yml` | Prometheus :9090, Alertmanager :9093, Grafana :3000, Mailpit :8025 | solo nodo1 |
| `monitoring/prometheus/`, `alertmanager/`, `grafana/` | Objetivos, reglas de alerta (Redis caído, réplica atrasada, conexiones, memoria, cluster degradado, CPU, disco) y datasource | — |

## Levantar el cluster desde cero

**1. En OCI (a mano, en la consola de cada cuenta).** Crear las 3 instancias Ubuntu y, en la
security list de cada VCN, permitir TCP desde las IPs públicas de los otros dos nodos a
`7000-7001` y `17000-17001`, y desde nodo1 a `9100, 9121, 9122`.

**2. Copiar el kit a cada nodo** (desde tu máquina):
```bash
scp -i <llave> -r 04_kit_oci ubuntu@<ip_publica>:~/redis-cluster
ssh -i <llave> ubuntu@<ip_publica>
cd ~/redis-cluster && cp .env.example .env && nano .env      # poner las claves reales
```

**3. Provisionar cada nodo** (en los 3, con su propia IP pública):
```bash
set -a; source .env; set +a
sudo -E bash provision_node.sh <ip_publica_de_este_nodo> 7000 7001
```

**4. Crear el cluster** (una sola vez, en cualquier nodo, con los 3 ya provisionados):
```bash
set -a; source .env; set +a
bash create_cluster.sh
```

**5. Exporters** (en los 3 nodos):
```bash
set -a; source .env; set +a
sudo -E bash monitoring/install_exporters.sh        # debe imprimir redis_up=1 por instancia
```

**6. Monitoreo** (solo en nodo1):
```bash
set -a; source .env; set +a
sudo -E bash monitoring/setup_monitor.sh
# abrir Grafana/Prometheus solo para tu IP (y lo mismo en la security list):
sudo iptables -I INPUT 6 -s <tu_ip>/32 -p tcp -m multiport --dports 3000,9090,9093,8025 -j ACCEPT
sudo netfilter-persistent save
```
En Grafana importar los dashboards **763** (Redis) y **1860** (Node Exporter Full).

## Verificar un nodo

```bash
read -s REDISCLI_AUTH; export REDISCLI_AUTH        # la clave no queda en pantalla ni en el historial
bash verify_node.sh                                 # termina en "Nodo OK"
redis-cli --cluster check 127.0.0.1:7000            # [OK] All 16384 slots covered
```
En Prometheus (`:9090/targets`) deben estar UP los 10 objetivos: 6 de redis, 3 de node y el propio Prometheus.

## Operación

| Tarea | Comando |
|---|---|
| Simular caída de un master | `sudo systemctl stop redis-7000` (con `kill -9`, systemd lo reinicia antes del timeout y no hay failover) |
| Medir la inactividad | `bash scripts/sonda.sh` en otra VM |
| Reincorporar el nodo caído | `sudo systemctl start redis-7000` → vuelve como réplica |
| Regresar los roles | `redis-cli -p 7000 CLUSTER FAILOVER` en el nodo que debe ser master, cuando `master_link_status:up` |
| Respaldo en caliente | `sudo -E bash scripts/backup_cluster.sh` → `/backup/<fecha>-<ip>-<puerto>.rdb` |
| Restaurar sin tocar el cluster | `redis-server --port 7099 --dir /tmp/redis-restore --dbfilename <respaldo>.rdb --daemonize yes` y consultar con `redis-cli -p 7099` |

## Lo que el kit no automatiza

- **Infraestructura de OCI:** crear las instancias, las VCN y las security lists de las dos cuentas.
- **Firewall del monitoreo web:** abrir 3000/9090/9093/8025 a la IP de quien consulta (paso 6).
- **Rebalanceo de masters:** si tras varios failovers una VM queda con 2 masters (`verify_node.sh` lo detecta), correr `CLUSTER FAILOVER` a mano.
- **Reincorporación:** levantar un nodo caído es manual (`systemctl start`); el cluster le asigna solo el rol de réplica.
- **Usuarios ACL de auditoría** (p. ej. `operador_jr`): se crean a mano y por instancia.
- **Alertas y dashboards de Grafana:** las reglas sí vienen; importar los dashboards y simular las alertas es manual.
- **Respaldos programados:** `backup_cluster.sh` se corre a mano; para programarlo hay un ejemplo de cron en su encabezado.
- **Cambio de contraseña:** cambiar `REDIS_PASS` exige actualizar `requirepass`/`masterauth` en las 6 instancias y en los exporters.

## Cambios respecto al kit de la Unidad 2

| Antes (Vagrant/Debian) | Ahora (OCI/Ubuntu) |
|---|---|
| `Vagrantfile` levantaba las VMs y corría los scripts | Las instancias se crean en OCI y los scripts se corren por SSH |
| IPs privadas 192.168.56.x | IPs públicas con `cluster-announce-ip` (dos cuentas, dos regiones) |
| Firewall con UFW sobre la subred | iptables + `netfilter-persistent`, por IP de cada nodo, además de las security lists |
| `Restart=no` | `Restart=always` (un crash se recupera solo; `systemctl stop` no) |
| nodo1 salía del cluster para ser VM de monitoreo | nodo1 sigue en el cluster y además corre el monitoreo |
| Grafana con `admin/admin` | Clave de Grafana desde `.env` |
