#!/usr/bin/env bash
# fish-once.sh — Pescador Yserver para GitHub Actions.
# Adaptado de yserver-retry.sh (rex, revisado por Apo 2026-11-27).
#
# Cambio 2026-12-26: GitHub estaba botando casi todos los schedules
# (16 corridas en ~3.5 días con cron cada 10 min), así que ya NO es
# un intento por corrida. Cada corrida que sí arranca pesca durante
# horas: ciclos de los 3 AD (pausa corta entre AD) cada ~10 min,
# hasta agotar FISH_DURATION_SECONDS. El grupo de concurrencia del
# workflow evita dos pescadores a la vez; la corrida en cola arranca
# cuando esta termina.
# - Si Yserver ya existe, sale sin crear otro.
# - Sin capacidad / Too Many Requests no tumban la corrida (exit 0),
#   para que el historial de Actions no se llene de rojo.
# - El resultado final va también al resumen de la corrida
#   (GITHUB_STEP_SUMMARY), visible sin abrir el log.
# - La llave SSH NO se genera aquí: viene del secreto YSERVER_SSH_PUB
#   (la pública de rex, ~/yserver-ssh/yserver.pub). La privada sigue
#   solo en rex; sin ella no se podría entrar al Yserver creado.
#
# Requisitos (los pone el workflow): oci CLI, jq, ~/.oci/config,
# y el archivo con la llave pública en $SSH_PUB_FILE.
# Ajustes por entorno (para pruebas): FISH_DURATION_SECONDS,
# FISH_CYCLE_SECONDS, FISH_PAUSE_SECONDS.

set -u
export OCI_CLI_SUPPRESS_FILE_PERMISSIONS_WARNING=True

REGION="us-ashburn-1"
NAME="Yserver"
SUBNET_NAME="subnet-ydmz"
SSH_PUB_FILE="${SSH_PUB_FILE:-$HOME/yserver-actions.pub}"
DURATION="${FISH_DURATION_SECONDS:-20400}"   # 5 h 40 min por corrida
CYCLE="${FISH_CYCLE_SECONDS:-600}"           # un ciclo de 3 AD cada ~10 min
PAUSE="${FISH_PAUSE_SECONDS:-30}"            # pausa entre AD del mismo ciclo
START="$(date +%s)"
DEADLINE=$(( START + DURATION ))
ATTEMPTS=0
LAST_RESULT="sin intentos todavía"

summary() {
  echo "$1"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '%s\n' "$1" >> "$GITHUB_STEP_SUMMARY"
  fi
}

# Duerme $1 segundos sin pasarse del deadline.
sleep_capped() {
  local secs="$1" left
  left=$(( DEADLINE - $(date +%s) ))
  [ "$secs" -gt "$left" ] && secs="$left"
  [ "$secs" -gt 0 ] && sleep "$secs"
  return 0
}

command -v oci >/dev/null || { echo "FALTA oci CLI"; exit 2; }
command -v jq >/dev/null || { echo "FALTA jq"; exit 2; }
[ -f "$HOME/.oci/config" ] || { echo "FALTA ~/.oci/config"; exit 2; }
[ -f "$SSH_PUB_FILE" ] || { echo "FALTA llave SSH pública en $SSH_PUB_FILE"; exit 2; }

TENANCY="$(awk -F= '/^tenancy=/{gsub(/[[:space:]]/,"",$2); print $2}' "$HOME/.oci/config" | head -1)"
[ -n "$TENANCY" ] || { echo "No pude leer tenancy= de ~/.oci/config"; exit 2; }
COMPARTMENT="$TENANCY"

mapfile -t ADS < <(oci iam availability-domain list --compartment-id "$TENANCY" \
  --query 'data[].name' 2>/dev/null | jq -r '.[]')
[ "${#ADS[@]}" -ge 1 ] || { echo "No pude listar los AD. Revisa la API key/config."; exit 2; }

SUBNET_ID="$(oci network subnet list --compartment-id "$COMPARTMENT" --region "$REGION" \
  --query "data[?\"display-name\"=='$SUBNET_NAME'] | [0].id" --raw-output 2>/dev/null)"
[ -n "$SUBNET_ID" ] && [ "$SUBNET_ID" != "null" ] || { echo "No encontre la subnet $SUBNET_NAME"; exit 2; }

IMAGE_ID="$(oci compute image list --compartment-id "$COMPARTMENT" --region "$REGION" \
  --operating-system "Canonical Ubuntu" --operating-system-version "24.04" \
  --shape "VM.Standard.A1.Flex" --sort-by TIMECREATED --sort-order DESC \
  --query 'data[0].id' --raw-output 2>/dev/null)"
[ -n "$IMAGE_ID" ] && [ "$IMAGE_ID" != "null" ] || { echo "No encontre imagen Ubuntu 24.04 para A1.Flex"; exit 2; }

# Si Yserver ya existe, no crear otro. Salida 0: misión cumplida.
check_existing() {
  local existing ip
  existing="$(oci compute instance list --compartment-id "$COMPARTMENT" --region "$REGION" \
    --display-name "$NAME" 2>/dev/null \
    | jq -r '.data[] | select(."lifecycle-state" != "TERMINATED" and ."lifecycle-state" != "TERMINATING") | .id' | head -1)"
  if [ -n "$existing" ]; then
    ip="$(oci compute instance list-vnics --instance-id "$existing" --region "$REGION" \
      --query 'data[0]."public-ip"' --raw-output 2>/dev/null)"
    summary "🎣 Yserver ya existe — IP publica: $ip (intentos en esta corrida: $ATTEMPTS)"
    exit 0
  fi
}

# Un intento de launch en el AD $1. Sale del script si pescó.
attempt() {
  local ad="$1" out id ip
  ATTEMPTS=$(( ATTEMPTS + 1 ))
  echo "[$(date -u +%H:%M:%S) UTC] Intento $ATTEMPTS: $ad — 2 OCPU / 12 GB"
  out="$(oci compute instance launch \
    --availability-domain "$ad" \
    --compartment-id "$COMPARTMENT" \
    --region "$REGION" \
    --display-name "$NAME" \
    --image-id "$IMAGE_ID" \
    --shape "VM.Standard.A1.Flex" \
    --shape-config '{"ocpus": 2, "memoryInGBs": 12}' \
    --subnet-id "$SUBNET_ID" \
    --assign-public-ip true \
    --metadata "{\"ssh_authorized_keys\": \"$(cat "$SSH_PUB_FILE")\"}" \
    --boot-volume-size-in-gbs 100 \
    --wait-for-state RUNNING --max-wait-seconds 300 2>&1)" && {
      id="$(printf '%s' "$out" | jq -r '.data.id // empty' 2>/dev/null)"
      if [ -z "$id" ]; then
        # Launch OK sin ID: el chequeo de existencia del próximo ciclo confirma.
        LAST_RESULT="launch OK sin ID en $ad, por confirmar"
        echo "El launch devolvio OK pero sin ID — reviso si Yserver existe."
        check_existing
        return 0
      fi
      ip="$(oci compute instance list-vnics --instance-id "$id" --region "$REGION" \
        --query 'data[0]."public-ip"' --raw-output 2>/dev/null)"
      summary "🎣 ¡CREADA! Yserver en $ad — 2 OCPU / 12 GB — IP publica: $ip (intento $ATTEMPTS de esta corrida)"
      exit 0
    }

  if printf '%s' "$out" | grep -qi "TooManyRequests\|429"; then
    LAST_RESULT="Too Many Requests en $ad"
    echo "Too many requests en $ad — pausa larga antes de seguir."
    sleep_capped 300
  elif printf '%s' "$out" | grep -qi "Out of.*capacity\|capacity"; then
    LAST_RESULT="Sin capacidad en $ad"
    echo "Sin capacidad en $ad para 2/12."
  else
    LAST_RESULT="Otro error en $ad"
    echo "Otro error en $ad (2/12): $(printf '%s' "$out" | tail -c 300)"
  fi
}

echo "Corrida ${GITHUB_RUN_NUMBER:-?}: pescando hasta $(( DURATION / 60 )) min, ciclo de ${#ADS[@]} AD cada ~$(( CYCLE / 60 )) min"
# El AD inicial rota por número de corrida, como antes.
IDX=$(( ${GITHUB_RUN_NUMBER:-0} % ${#ADS[@]} ))

while [ "$(date +%s)" -lt "$DEADLINE" ]; do
  CYCLE_START="$(date +%s)"
  check_existing
  for _ in "${ADS[@]}"; do
    [ "$(date +%s)" -lt "$DEADLINE" ] || break
    attempt "${ADS[$IDX]}"
    IDX=$(( (IDX + 1) % ${#ADS[@]} ))
    sleep_capped "$PAUSE"
  done
  # Espera lo que falte del ciclo (los intentos ya consumieron parte).
  REMAINING=$(( CYCLE_START + CYCLE - $(date +%s) ))
  [ "$REMAINING" -gt 0 ] && sleep_capped "$REMAINING"
done

summary "🎣 Sin pescar en esta corrida: $ATTEMPTS intentos en $(( DURATION / 60 )) min. Último resultado: $LAST_RESULT. La próxima corrida sigue."
exit 0
