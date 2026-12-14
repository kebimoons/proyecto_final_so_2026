# Rol 3 - Segunda correccion experimental

## Cambios implementados

- Opcion --reset-config para redespliegues controlados.
- Respaldo y regeneracion de configuraciones persistentes.
- Conservacion de volumenes y archivos AOF.
- down-after-milliseconds: 2000 a 10000.
- failover-timeout: 5000 a 60000.
- Validacion de quorum, master y estado TILT.
- Tiempo de espera configurable y diagnosticos adicionales.

## Resultados locales

- Cinco respaldos completos verificados.
- Cinco configuraciones regeneradas correctamente.
- Replicacion inicial confirmada.
- Tres Sentinels desplegados.
- Validacion final fallida por TILT recurrente.

## Prueba experimental de CPU

Se aumentaron temporalmente las cuotas de Redis a 1 vCPU
y las de Sentinel a 0.25 vCPU.

Los porcentajes de periodos con throttling durante
el intervalo observado fueron:

- Sentinel 1: 1.05%.
- Sentinel 2: 0.00%.
- Sentinel 3: 0.06%.

Los tres Sentinels permanecieron en TILT.
No se obtuvieron muestras finales completas de Redis.
La prueba se considera exploratoria.

Las cuotas originales fueron restauradas:
Redis 0.75 vCPU y Sentinel 0.15 vCPU.

## Limitaciones

La VM registro anomalias de clocksource, soft lockups,
timeouts y congelamientos, incluso sin la aplicacion
ni MySQL ejecutandose.

No se ha determinado la causa raiz.

Algunas evidencias no pudieron guardarse debido a
congelamientos y errores del portapapeles.

La opcion --reset-config no constituye una recuperacion
automatica de failover. Puede descartar datos divergentes
al restablecer la replicacion.

## Pendientes

- Validacion externa en otra VM.
- Despliegue con volumenes nuevos.
- Recuperacion desde roles persistentes invertidos.
- Estabilidad de Sentinel fuera de TILT.
- Prueba de cache bajo carga.
- Failover coordinado con Rol 6.

Estado: correccion experimental, no definitiva.
