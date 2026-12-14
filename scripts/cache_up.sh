#!/usr/bin/env bash
# ==============================================================================
# cache_up.sh - Rol 3: Especialista en Cache HA y Memoria
# Redis Master, Redis Replica y tres instancias de Redis Sentinel.
# Grupo 1IL143
# ==============================================================================
set -euo pipefail

# Modo de inicializacion
RESET_CONFIG=0

case "${1:-}" in
    "")
        ;;
    --reset-config)
        RESET_CONFIG=1
        ;;
    *)
        echo "Uso: $0 [--reset-config]" >&2
        exit 1
        ;;
esac

if [ "$#" -gt 1 ]; then
    echo "Uso: $0 [--reset-config]" >&2
    exit 1
fi

if [ "$RESET_CONFIG" -eq 1 ]; then
    echo "[AVISO] Se reconstruira la topologia inicial."
    echo "[AVISO] Usar solo en redespliegues controlados."
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
NET_NAME="ha-net"
IMAGE="redis:7-alpine"

HOST_CPUS="$(nproc)"
HOST_MEM_MB="$(awk '/MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo)"

echo "[cache_up] VM detectada: ${HOST_CPUS} vCPUs | ${HOST_MEM_MB} MB RAM"

# Presupuesto de recursos configurable
REDIS_CPUS="${REDIS_CPUS:-0.75}"
REDIS_MEM="${REDIS_MEM:-512m}"
REDIS_MEM_RES="${REDIS_MEM_RES:-256m}"
REDIS_PIDS="${REDIS_PIDS:-64}"

# Tiempo de espera configurable para la replicacion
REDIS_SYNC_TIMEOUT="${REDIS_SYNC_TIMEOUT:-180}"

if ! [[ "$REDIS_SYNC_TIMEOUT" =~ ^[1-9][0-9]*$ ]]; then
    echo "[ERROR] REDIS_SYNC_TIMEOUT debe ser un entero positivo." >&2
    exit 1
fi


SENTINEL_CPUS="${SENTINEL_CPUS:-0.15}"
SENTINEL_MEM="${SENTINEL_MEM:-64m}"
SENTINEL_MEM_RES="${SENTINEL_MEM_RES:-32m}"
SENTINEL_PIDS="${SENTINEL_PIDS:-32}"

# Evitar reemplazar accidentalmente una topologia existente
for node in redis-master redis-replica redis-sentinel-{1..3}; do
    if docker container inspect "$node" >/dev/null 2>&1; then
        echo "[ERROR] El contenedor $node ya existe." >&2
        echo "[ERROR] Revise la topologia antes de redesplegar." >&2
        exit 1
    fi
done

# Descargar imagen si no existe
if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    docker pull "$IMAGE"
fi

# Red compartida
if ! docker network inspect "$NET_NAME" >/dev/null 2>&1; then
    docker network create "$NET_NAME"
fi

# Volumenes persistentes independientes
docker volume create redis_master_data
docker volume create redis_replica_data

# Configuraciones persistentes y reescribibles
init_config() {
    local volume="$1"
    local source="$2"
    local target="$3"

    docker volume create "$volume"

    docker run --rm \
        -v "${volume}:/data" \
        -v "${source}:/seed.conf:ro" \
        "$IMAGE" sh -ec '
            if [ "$2" = "1" ] && [ -f "/data/$1" ]; then
                BACKUP="$(mktemp "/data/$1.backup.XXXXXX")"
                cp -p "/data/$1" "$BACKUP"
                echo "[backup] $BACKUP"
            fi

            if [ "$2" = "1" ] || [ ! -f "/data/$1" ]; then
                cp /seed.conf "/data/$1"
                echo "[config] Regenerada: /data/$1"
            fi
            chown redis:redis /data "/data/$1"
            chmod 750 /data
            chmod 640 "/data/$1"
        ' sh "$target" "$RESET_CONFIG"
}

init_config redis_master_data \
    "${ROOT_DIR}/config/redis/redis_master.conf" redis.conf

init_config redis_replica_data \
    "${ROOT_DIR}/config/redis/redis_replica.conf" redis.conf

# Esperar disponibilidad de Redis o Sentinel
wait_redis() {
    local node="$1"
    local port="$2"

    for ((attempt=1; attempt<=60; attempt++)); do
        if timeout 10s docker exec "$node" redis-cli -p "$port" ping \
            2>/dev/null | grep -qx PONG; then
            echo "[OK] $node disponible."
            return 0
        fi
        sleep 1
    done

    echo "[ERROR] $node no responde." >&2
    docker logs --tail 30 "$node" >&2 || true
    return 1
}

# Redis Master
echo "[cache_up] Desplegando redis-master..."

docker run -d \
    --name redis-master \
    --network "$NET_NAME" \
    --cpus "$REDIS_CPUS" \
    --memory "$REDIS_MEM" \
    --memory-reservation "$REDIS_MEM_RES" \
    --memory-swap "$REDIS_MEM" \
    --pids-limit "$REDIS_PIDS" \
    --oom-score-adj=400 \
    --restart no \
    -v redis_master_data:/data \
    "$IMAGE" \
    redis-server /data/redis.conf

wait_redis redis-master 6379

# Redis Replica
echo "[cache_up] Desplegando redis-replica..."

docker run -d \
    --name redis-replica \
    --network "$NET_NAME" \
    --cpus "$REDIS_CPUS" \
    --memory "$REDIS_MEM" \
    --memory-reservation "$REDIS_MEM_RES" \
    --memory-swap "$REDIS_MEM" \
    --pids-limit "$REDIS_PIDS" \
    --oom-score-adj=400 \
    --restart no \
    -v redis_replica_data:/data \
    "$IMAGE" \
    redis-server /data/redis.conf

wait_redis redis-replica 6379

# Diagnostico de replicacion
replication_diagnostics() {
    for node in redis-master redis-replica; do
        echo "===== DIAGNOSTICO $node =====" >&2
        timeout 10s docker inspect -f             'Estado={{.State.Status}} OOMKilled={{.State.OOMKilled}}'             "$node" >&2 || true
        timeout 10s docker exec "$node"             redis-cli INFO replication >&2 || true
        timeout 10s docker logs --tail 50 "$node" >&2 || true
    done
}

# Esperar sincronizacion completa de la replica
echo "[cache_up] Esperando replicacion (${REDIS_SYNC_TIMEOUT}s)..."

REPL_OK=0
DEADLINE=$((SECONDS + REDIS_SYNC_TIMEOUT))

while (( SECONDS < DEADLINE )); do
    MASTER_INFO="$(timeout 5s docker exec redis-master         redis-cli INFO replication | tr -d '\r' || true)"

    REPLICA_INFO="$(timeout 5s docker exec redis-replica         redis-cli INFO replication | tr -d '\r' || true)"

    if grep -qx 'role:slave' <<< "$MASTER_INFO" ||
       grep -qx 'role:master' <<< "$REPLICA_INFO"; then
        echo "[ERROR] Los roles persistentes no coinciden con la topologia inicial." >&2
        echo "[ERROR] Posible failover previo." >&2
        echo "[ERROR] No se modificaran los roles automaticamente." >&2
        echo "[ERROR] Para reconstruir la cache, retire los contenedores" >&2
        echo "[ERROR] y ejecute cache_up.sh --reset-config." >&2
        replication_diagnostics
        exit 1
    fi

    if grep -qx 'role:master' <<< "$MASTER_INFO" &&
       grep -qx 'role:slave' <<< "$REPLICA_INFO" &&
       grep -qx 'master_host:redis-master' <<< "$REPLICA_INFO" &&
       grep -qx 'master_link_status:up' <<< "$REPLICA_INFO" &&
       grep -qx 'master_sync_in_progress:0' <<< "$REPLICA_INFO" &&
       grep -qx 'connected_slaves:1' <<< "$MASTER_INFO"; then
        REPL_OK=1
        break
    fi

    sleep 2
done

if [ "$REPL_OK" -ne 1 ]; then
    echo "[ERROR] La replica no se sincronizo dentro del tiempo esperado." >&2
    replication_diagnostics
    exit 1
fi

echo "[OK] Replicacion completa y roles verificados."

# Tres instancias independientes de Sentinel
for i in 1 2 3; do
    SENTINEL_VOLUME="redis_sentinel_${i}_data"

    init_config "$SENTINEL_VOLUME" \
        "${ROOT_DIR}/config/redis/sentinel.conf" sentinel.conf

    echo "[cache_up] Desplegando redis-sentinel-${i}..."

    docker run -d \
        --name "redis-sentinel-${i}" \
        --network "$NET_NAME" \
        --cpus "$SENTINEL_CPUS" \
        --memory "$SENTINEL_MEM" \
        --memory-reservation "$SENTINEL_MEM_RES" \
        --memory-swap "$SENTINEL_MEM" \
        --pids-limit "$SENTINEL_PIDS" \
        --oom-score-adj=0 \
        --restart no \
        --user redis \
        -v "${SENTINEL_VOLUME}:/data" \
        "$IMAGE" \
        redis-sentinel /data/sentinel.conf

    wait_redis "redis-sentinel-${i}" 26379
done

# Verificar descubrimiento y quorum de los tres Sentinels
echo "[cache_up] Verificando quorum..."

QUORUM_OK=0
SENTINEL_TIMEOUT="${SENTINEL_TIMEOUT:-180}"

if ! [[ "$SENTINEL_TIMEOUT" =~ ^[1-9][0-9]*$ ]]; then
    echo "[ERROR] SENTINEL_TIMEOUT invalido." >&2
    exit 1
fi

DEADLINE=$((SECONDS + SENTINEL_TIMEOUT))

while (( SECONDS < DEADLINE )); do
    READY=0

    for i in 1 2 3; do
        RESULT="$(timeout 10s docker exec "redis-sentinel-${i}" \
            redis-cli -p 26379 SENTINEL CKQUORUM mymaster || true)"

        SENTINEL_INFO="$(timeout 10s docker exec "redis-sentinel-${i}" \
            redis-cli -p 26379 INFO sentinel | tr -d '\r' || true)"

        MASTER_ADDR="$(timeout 10s docker exec "redis-sentinel-${i}" \
            redis-cli --raw -p 26379 SENTINEL GET-MASTER-ADDR-BY-NAME mymaster \
            | tr -d '\r' || true)"

        if [[ "$RESULT" == "OK 3 usable Sentinels"* ]] &&
           grep -qx 'sentinel_tilt:0' <<< "$SENTINEL_INFO" &&
           [[ "$MASTER_ADDR" == $'redis-master\n6379' ]]; then
            READY=$((READY + 1))
        else
            echo "[AVISO] Sentinel $i aun no esta listo."
        fi
    done

    if [ "$READY" -eq 3 ]; then
        QUORUM_OK=1
        break
    fi

    sleep 1
done

if [ "$QUORUM_OK" -ne 1 ]; then
    echo "[ERROR] Sentinel no alcanzo un estado operativo estable." >&2

    for i in 1 2 3; do
        echo "===== DIAGNOSTICO SENTINEL $i =====" >&2
        timeout 10s docker exec "redis-sentinel-${i}" \
            redis-cli -p 26379 INFO sentinel >&2 || true
        timeout 10s docker logs --tail 30 \
            "redis-sentinel-${i}" >&2 || true
    done

    exit 1
fi

echo "===== REDIS MASTER ====="
timeout 15s docker exec redis-master redis-cli INFO replication

echo "===== REDIS REPLICA ====="
timeout 15s docker exec redis-replica redis-cli INFO replication

echo "===== SENTINEL MASTER ====="
timeout 15s docker exec redis-sentinel-1 redis-cli -p 26379 \
    SENTINEL master mymaster

echo "===== SENTINEL QUORUM ====="
for i in 1 2 3; do
    timeout 15s docker exec "redis-sentinel-${i}" redis-cli -p 26379 \
        SENTINEL CKQUORUM mymaster
done

echo "===== CONTENEDORES REDIS ====="
timeout 15s docker ps --filter name=redis \
    --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'

echo "[OK] Redis HA desplegado correctamente."
