#!/usr/bin/env bash
# ==============================================================================
# falla.sh - Rol 6 (Ingeniero de Caos, Failover HA y Documentacion)
# Inyeccion controlada de fallos para el Experimento 5.4.
# Uso: ./scripts/falla.sh <app|redis|mysql|oom_high|oom_max|restore>
# Cada fallo deja su linea de tiempo en logs/falla_<modo>.txt
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
LOGS_DIR="${ROOT_DIR}/logs"
mkdir -p "$LOGS_DIR"

MODE="${1:-}"
if [ -z "$MODE" ]; then
  echo "Uso: $0 <app|redis|mysql|oom_high|oom_max|restore>" >&2
  exit 1
fi

now_ms() { date +%s%3N; }
log() { echo "[falla:${MODE}] $*" | tee -a "${LOGS_DIR}/falla_${MODE}.txt"; }
need() { docker inspect "$1" >/dev/null 2>&1 || { echo "[falla:${MODE}] ERROR: no existe el contenedor '$1'. Levanta el stack primero." >&2; exit 1; }; }

sentinel_master() {
  # Imprime el host del master actual segun el primer Sentinel que responda.
  local s out
  for s in redis-sentinel-1 redis-sentinel-2 redis-sentinel-3; do
    out="$(docker exec "$s" redis-cli -p 26379 SENTINEL get-master-addr-by-name mymaster 2>/dev/null | head -1 || true)"
    [ -n "$out" ] && { echo "$out"; return 0; }
  done
  return 1
}

mysql_pw() {
  docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$1" | sed -n 's/^MYSQL_ROOT_PASSWORD=//p' | head -1
}
mysqlq() { # mysqlq <contenedor> <sql>
  docker exec -e MYSQL_PWD="$(mysql_pw "$1")" "$1" mysql -uroot -N -B -e "$2" 2>/dev/null
}

case "$MODE" in
  app)
    need app-1
    log "Estado previo: $(docker ps --format '{{.Names}}' | grep '^app-' | tr '\n' ' ')"
    T_KILL="$(now_ms)"
    docker kill app-1 >/dev/null
    log "t=${T_KILL} ms: app-1 eliminada (docker kill). nginx debe reenviar a las replicas sanas."
    log "Estado posterior: $(docker ps --format '{{.Names}}' | grep '^app-' | tr '\n' ' ')"
    ;;

  redis)
    need redis-master
    OLD="$(sentinel_master || true)"
    [ -n "$OLD" ] || { echo "[falla:redis] ERROR: ningun Sentinel responde." >&2; exit 1; }
    log "Master actual segun Sentinel: ${OLD}"
    T_KILL="$(now_ms)"
    docker kill redis-master >/dev/null
    log "t=${T_KILL} ms: redis-master eliminado."
    NEW=""
    for _ in $(seq 1 600); do
      NEW="$(sentinel_master || true)"
      if [ -n "$NEW" ] && [ "$NEW" != "$OLD" ]; then break; fi
      NEW=""
      sleep 0.5
    done
    if [ -z "$NEW" ]; then
      log "ERROR: Sentinel no promovio una replica en 300 s."
      exit 1
    fi
    T_PROM="$(now_ms)"
    log "t=${T_PROM} ms: Sentinel promovio a ${NEW} (promocion en $(( T_PROM - T_KILL )) ms)."
    log "Rol de redis-replica: $(docker exec redis-replica redis-cli ROLE 2>/dev/null | head -1)"
    ;;

  mysql)
    need mysql-master; need mysql-replica
    DB="ha_db"; TABLE="registros"
    COL="${CANARIO_COL:-$(mysqlq mysql-master "SELECT COLUMN_NAME FROM information_schema.COLUMNS WHERE TABLE_SCHEMA='${DB}' AND TABLE_NAME='${TABLE}' AND EXTRA NOT LIKE '%auto_increment%' AND DATA_TYPE IN ('varchar','char','text') ORDER BY ORDINAL_POSITION LIMIT 1")}"
    [ -n "$COL" ] || { echo "[falla:mysql] ERROR: no encontre columna de texto en ${DB}.${TABLE}. Define CANARIO_COL=<columna>." >&2; exit 1; }

    CANARIO="canario_$(date +%s)"
    # La tabla registros(clave, valor) exige valor (TEXT NOT NULL, sin valor por defecto).
    VCOL="${CANARIO_VAL_COL:-valor}"
    mysqlq mysql-master "INSERT INTO ${DB}.${TABLE} (${COL}, ${VCOL}) VALUES ('${CANARIO}', 'canario de falla.sh')"
    BEFORE="$(mysqlq mysql-master "SELECT COUNT(*) FROM ${DB}.${TABLE}")"
    log "Canario '${CANARIO}' insertado en mysql-master (columna ${COL}). Filas totales: ${BEFORE}"

    GTID="$(mysqlq mysql-master "SELECT @@GLOBAL.gtid_executed" | tr -d '\n ')"
    SYNC="$(mysqlq mysql-replica "SELECT WAIT_FOR_EXECUTED_GTID_SET('${GTID}', 10)" || echo -1)"
    log "Replica sincronizada con el GTID del master (0 = si): ${SYNC}"

    T_KILL="$(now_ms)"
    docker kill mysql-master >/dev/null
    log "t=${T_KILL} ms: mysql-master eliminado."

    mysqlq mysql-replica "STOP REPLICA; SET GLOBAL super_read_only=OFF; SET GLOBAL read_only=OFF;"
    T_PROM="$(now_ms)"
    log "t=${T_PROM} ms: mysql-replica promovida a primaria ($(( T_PROM - T_KILL )) ms despues de la caida)."

    AFTER="$(mysqlq mysql-replica "SELECT COUNT(*) FROM ${DB}.${TABLE}")"
    FOUND="$(mysqlq mysql-replica "SELECT COUNT(*) FROM ${DB}.${TABLE} WHERE ${COL}='${CANARIO}'")"
    log "En la replica promovida: filas=${AFTER} (antes ${BEFORE}), canario encontrado=${FOUND}"
    if [ "$AFTER" = "$BEFORE" ] && [ "$FOUND" = "1" ]; then
      log "RESULTADO: 0 perdida de datos (canario presente y conteo intacto)."
    else
      log "RESULTADO: HAY PERDIDA DE DATOS. Revisar GTID/sync_binlog."
      exit 1
    fi
    ;;

  oom_high)
    # Implementado por Rol 3 (redis_oom.sh). Se conserva tal como esta en dev.
    bash "$(dirname "$0")/redis_oom.sh" oom_high
    ;;
  oom_max)
    # Implementado por Rol 3 (redis_oom.sh). Se conserva tal como esta en dev.
    bash "$(dirname "$0")/redis_oom.sh" oom_max
    ;;

  restore)
    # Deja el stack igual que al inicio, para que cada repeticion parta del mismo estado.
    # cache_up.sh se niega a correr si ya existen contenedores Redis, y tras un failover
    # los roles quedan invertidos, asi que se limpia todo (con volumenes) y se levanta de nuevo.
    log "Limpiando contenedores y volumenes..."
    "${SCRIPT_DIR}/cleanup.sh" --volumes
    for s in db_up.sh cache_up.sh stack_up.sh; do
      log "Ejecutando ${s}..."
      "${SCRIPT_DIR}/${s}"
    done
    TILT="$(docker exec redis-sentinel-1 redis-cli -p 26379 INFO sentinel 2>/dev/null | tr -d '\r' | sed -n 's/^sentinel_tilt://p')"
    log "Sentinel TILT (debe ser 0): ${TILT:-desconocido}"
    for _ in $(seq 1 30); do
      CODE="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/health || true)"
      [ "$CODE" = "200" ] && { log "Stack restaurado: /health = 200"; exit 0; }
      sleep 1
    done
    log "AVISO: /health no devolvio 200 tras restaurar."
    exit 1
    ;;

  *)
    echo "Modo invalido: $MODE. Use: app|redis|mysql|oom_high|oom_max|restore" >&2
    exit 1
    ;;
esac
