#!/usr/bin/env bash
# Lo invoca el workflow de GitHub Actions.
# Consulta el capacity report y solo crea un job de apply si hay cupo (AVAILABLE).
set -u

STACK_ID="ocid1.ormstack.oc1.sa-santiago-1.amaaaaaaaoak2ryatr4zwptost5insl23iuzjwr5pxgp6omec7dvogj627mq"
TENANCY_ID="ocid1.tenancy.oc1..aaaaaaaaofjddiis5b2z3lht3mwhwbvyvjz2dd7f6yxr6p2edcridpfx73aq"
REGION="sa-santiago-1"
AD="FdSQ:SA-SANTIAGO-1-AD-1"
INSTANCE_NAME="dokploy"
SHAPE_JSON='[{"instanceShape":"VM.Standard.A1.Flex","instanceShapeConfig":{"ocpus":1,"memoryInGBs":6}}]'
WAIT_SECONDS=300          # máximo que esperamos al job dentro de este run

log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $*"; }

# 1) ¿Ya existe la instancia? Entonces no hacemos nada.
existing=$(oci compute instance list \
  --compartment-id "$TENANCY_ID" --region "$REGION" \
  --display-name "$INSTANCE_NAME" \
  --query 'data[0].id' --raw-output 2>/dev/null || true)

if [ -n "${existing:-}" ] && [ "$existing" != "None" ] && [ "$existing" != "null" ]; then
  log "La instancia '$INSTANCE_NAME' ya existe ($existing). Nada que hacer."
  exit 0
fi

# 2) ¿Hay un job activo en el stack? No crear otro.
last_state=$(oci resource-manager job list \
  --stack-id "$STACK_ID" --region "$REGION" \
  --sort-by TIMECREATED --sort-order DESC --limit 1 \
  --query 'data[0]."lifecycle-state"' --raw-output 2>/dev/null || true)
log "Último job del stack: ${last_state:-desconocido}"

case "${last_state:-}" in
  ACCEPTED|IN_PROGRESS|CANCELING)
    log "Ya hay un job activo en el stack; no creo otro. El próximo ciclo revisará."
    exit 0
    ;;
esac

# 3) Capacity report (API sin efectos secundarios).
status=$(oci compute compute-capacity-report create \
  --compartment-id "$TENANCY_ID" \
  --availability-domain "$AD" \
  --shape-availabilities "$SHAPE_JSON" \
  --region "$REGION" \
  --no-retry \
  --query 'data."shape-availabilities"[0]."availability-status"' \
  --raw-output 2>&1 | awk 'NF { line=$0 } END { print line }' | tr -d '\r' || true)
log "Capacidad A1.Flex 1 OCPU/6 GB en $AD: ${status:-sin respuesta}"

case "${status:-}" in
  AVAILABLE)
    log "El capacity report dice AVAILABLE. Creando job de apply..."
    ;;
  OUT_OF_HOST_CAPACITY|HARDWARE_NOT_SUPPORTED|INVALID_CONFIG)
    log "Sin cupo por ahora. El próximo ciclo vuelve a consultar."
    exit 0
    ;;
  *)
    log "Respuesta inesperada del capacity report."
    exit 1
    ;;
esac

# 4) Crear job de apply (auto-aprobado).
err_file="${RUNNER_TEMP:-/tmp}/orm-create-err.txt"
job_id=$(oci resource-manager job create-apply-job \
  --stack-id "$STACK_ID" \
  --execution-plan-strategy AUTO_APPROVED \
  --display-name "gh-retry-$(date -u +%Y%m%d-%H%M%S)" \
  --region "$REGION" \
  --no-retry \
  --query 'data.id' --raw-output 2>"$err_file") || rc=$?
rc=${rc:-0}

if [ "$rc" -ne 0 ] || [ -z "${job_id:-}" ]; then
  log "No se pudo crear el job (rc=$rc):"
  cat "$err_file" 2>/dev/null || true
  if grep -qiE 'TooManyRequests|Too many requests|"status": 429' "$err_file" 2>/dev/null; then
    log "Resource Manager limitó la tasa (429). El próximo ciclo reintentará."
    exit 0
  fi
  exit 1
fi
log "Job creado: $job_id"

# 5) Esperar a que termine.
state=""
elapsed=0
while [ "$elapsed" -lt "$WAIT_SECONDS" ]; do
  sleep 10
  elapsed=$((elapsed + 10))
  state=$(oci resource-manager job get \
    --job-id "$job_id" --region "$REGION" \
    --query 'data."lifecycle-state"' --raw-output 2>/dev/null || echo "UNKNOWN")
  log "  estado: $state (${elapsed}s)"
  if [ "$state" = "SUCCEEDED" ]; then
    log "LISTO: el job terminó SUCCEEDED. La instancia fue creada."
    exit 0
  fi
  if [ "$state" = "FAILED" ] || [ "$state" = "CANCELED" ]; then
    break
  fi
done

if [ "$state" != "FAILED" ] && [ "$state" != "CANCELED" ]; then
  log "El job sigue en estado '${state:-desconocido}' tras ${WAIT_SECONDS}s; el próximo ciclo lo detectará."
  exit 0
fi

# 6) Falló: distinguir falta de capacidad de un error real.
log "El job terminó en estado $state. Revisando el log..."
log_file="${RUNNER_TEMP:-/tmp}/orm-job-log.txt"
oci resource-manager job get-job-logs-content \
  --job-id "$job_id" --region "$REGION" > "$log_file" 2>/dev/null || true

if grep -q "Out of host capacity" "$log_file"; then
  log "Fallo por capacidad (el cupo se esfumó entre el reporte y el apply). El próximo ciclo vuelve a consultar."
  exit 0
fi

log "El fallo NO parece ser por capacidad. Últimas líneas del log:"
tail -n 20 "$log_file" 2>/dev/null || true
exit 1
