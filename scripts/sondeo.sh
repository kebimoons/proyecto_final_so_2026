#!/usr/bin/env bash
# ==============================================================================
# sondeo.sh - Rol 6 (Ingeniero de Caos, Failover HA y Documentacion)
# Monitoreo continuo HTTP cada ~100 ms durante un failover y calculo de MTTR.
# Uso: ./scripts/sondeo.sh <escenario> [DURACION_SEG] [URL]
# Salidas:
#   logs/sondeo_<escenario>.csv   una fila por sonda
#   logs/mttr_<escenario>.txt     resumen (sondas, errores, disponibilidad, MTTR)
# Variables opcionales:
#   SONDEO_INTERVALO   pausa entre sondas en segundos (defecto 0.1)
#   SONDEO_RECUPERACION  200 consecutivos para dar por recuperado (defecto 3)
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
LOGS_DIR="${ROOT_DIR}/logs"
mkdir -p "$LOGS_DIR"

SCENARIO="${1:-failover}"
DURATION="${2:-20}"
URL="${3:-http://127.0.0.1:8080/api/datos?id=1}"
INTERVAL="${SONDEO_INTERVALO:-0.1}"
RECOVERY_N="${SONDEO_RECUPERACION:-3}"

CSV="${LOGS_DIR}/sondeo_${SCENARIO}.csv"
SUMMARY="${LOGS_DIR}/mttr_${SCENARIO}.txt"
BODY_FILE="$(mktemp)"
trap 'rm -f "$BODY_FILE"' EXIT

now_ms() { date +%s%3N; }

echo "[sondeo] Escenario=${SCENARIO} | Duracion=${DURATION}s | URL=${URL}"
echo "timestamp_ms,elapsed_ms,http_code,latencia_ms,contenedor,origen" > "$CSV"

T0="$(now_ms)"
END=$(( T0 + DURATION * 1000 ))

while :; do
  TS="$(now_ms)"
  [ "$TS" -ge "$END" ] && break

  : > "$BODY_FILE"
  OUT="$(curl -s -o "$BODY_FILE" -w '%{http_code} %{time_total}' \
        --connect-timeout 0.5 --max-time 1 "$URL" 2>/dev/null || true)"
  [ -n "$OUT" ] || OUT="000 0"
  CODE="${OUT%% *}"
  LAT_MS="$(awk -v t="${OUT##* }" 'BEGIN { printf "%d", t * 1000 }')"

  BODY="$(tr -d '\n' < "$BODY_FILE")"
  CONT="$( { grep -oE '"container" *: *"[^"]*"' <<<"$BODY" || true; } | head -1 | cut -d'"' -f4)"
  ORIG="$( { grep -oE '"source" *: *"[^"]*"' <<<"$BODY" || true; } | head -1 | cut -d'"' -f4)"

  echo "${TS},$(( TS - T0 )),${CODE},${LAT_MS},${CONT:--},${ORIG:--}" >> "$CSV"
  sleep "$INTERVAL"
done

# ------------------------------------------------------------------------------
# Resumen: disponibilidad y MTTR.
# MTTR = ms desde la primera respuesta != 200 hasta la primera sonda de una racha
# de RECOVERY_N respuestas 200 consecutivas (recuperacion sostenida).
# Precision aproximada: +/- (intervalo + latencia de una sonda).
# ------------------------------------------------------------------------------
STATS="$(awk -F, -v N="$RECOVERY_N" '
  NR == 1 { next }
  {
    n++; ts = $1; el = $2; code = $3; last = ts
    if (code == 200) ok++; else err++
    if (!in_out) {
      if (code != 200) { in_out = 1; start = ts; run = 0; episodes_open++
                         if (first_el == "") first_el = el }
    } else {
      if (code == 200) {
        run++; if (run == 1) cand = ts
        if (run >= N) { d = cand - start; if (d > max) max = d
                        sum += d; rec++; in_out = 0; run = 0 }
      } else run = 0
    }
  }
  END {
    unresolved = in_out ? last - start : 0
    printf "%d %d %d %d %d %d %d %s\n", n, ok, err, rec, max, sum, unresolved, (first_el == "" ? "-" : first_el)
  }' "$CSV")"

read -r TOTAL OK ERR REC MTTR_MAX MTTR_SUM UNRES FIRST_EL <<<"$STATS"
AVAIL="$(awk -v o="$OK" -v t="$TOTAL" 'BEGIN { if (t > 0) printf "%.2f", o * 100 / t; else print "0.00" }')"
MTTR_AVG="$(awk -v s="$MTTR_SUM" -v r="$REC" 'BEGIN { if (r > 0) printf "%d", s / r; else print 0 }')"

# Latencia de las respuestas 200 (p50 / p99)
read -r P50 P99 <<<"$(awk -F, 'NR > 1 && $3 == 200 { print $4 }' "$CSV" | sort -n | awk '
  { a[NR] = $1 }
  END { if (NR == 0) { print "-", "-"; exit }
        i50 = int((NR * 50 + 99) / 100); i99 = int((NR * 99 + 99) / 100)
        print a[i50], a[i99] }')"

{
  echo "=== Resumen sondeo: ${SCENARIO} ==="
  echo "URL                         : ${URL}"
  echo "Ventana                     : ${DURATION} s (sonda cada ~$(awk -v i="$INTERVAL" 'BEGIN{printf "%d", i*1000}') ms)"
  echo "Total de sondas             : ${TOTAL}"
  echo "Respuestas HTTP 200         : ${OK}"
  echo "Errores (!= 200)            : ${ERR}"
  echo "Disponibilidad              : ${AVAIL} %"
  echo "Latencia p50 / p99 (200)    : ${P50} ms / ${P99} ms"
  echo "Primer fallo (t desde inicio): ${FIRST_EL} ms"
  echo "Interrupciones recuperadas  : ${REC}"
  if [ "$ERR" -eq 0 ]; then
    echo "MTTR maximo observado       : 0 ms (sin interrupcion: 0 errores)"
  else
    echo "MTTR maximo observado       : ${MTTR_MAX} ms"
    echo "MTTR promedio               : ${MTTR_AVG} ms"
  fi
  if [ "$UNRES" -gt 0 ]; then
    echo "AVISO: el servicio NO se recupero dentro de la ventana (${UNRES} ms sin 200 al final)."
  fi
  echo "Criterio de recuperacion    : ${RECOVERY_N} respuestas 200 consecutivas"
} | tee "$SUMMARY"
