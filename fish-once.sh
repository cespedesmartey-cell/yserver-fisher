#!/usr/bin/env bash
# fish-once.sh — Un intento del pescador Yserver, pensado para GitHub Actions.
# Adaptado de yserver-retry.sh (rex, revisado por Apo 2026-11-27).
# Diferencias con rex:
#   - Sin loop infinito y sin dormir 5/15/30 min: cada corrida de Actions
#     hace UN solo intento en UN solo AD, y la próxima corrida (cron)
#     es la pausa. Así cada corrida dura ~1 min y no quema minutos.
#   - El AD rota por número de corrida: GITHUB_RUN_NUMBER % nº de AD.
#     Con cron cada 10 min, cada AD se prueba cada ~30 min, igual que rex.
#   - Si no hay capacidad o hay Too Many Requests, sale con 0
#     ("sin capacidad, la próxima corrida reintenta"), no con error,
#     para que el historial de Actions no se llene de rojo.
#   - La llave SSH NO se genera aquí: viene del secreto YSERVER_SSH_PUB
#     (la pública de rex, ~/yserver-ssh/yserver.pub). La privada sigue
#     solo en rex; sin ella no se podría entrar al Yserver creado.
#
# Requisitos (los pone el workflow): oci CLI, jq, ~/.oci/config,
# y el archivo con la llave pública en $SSH_PUB_FILE.

set -u
export OCI_CLI_SUPPRESS_FILE_PERMISSIONS_WARNING=True

REGION="us-ashburn-1"
NAME="Yserver"
SUBNET_NAME="subnet-ydmz"
SSH_PUB_FILE="${SSH_PUB_FILE:-$HOME/yserver-actions.pub}"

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

# Rotación: corrida N -> AD[N % nºAD]. Así no se repite el mismo AD siempre.
IDX=$(( ${GITHUB_RUN_NUMBER:-0} % ${#ADS[@]} ))
AD="${ADS[$IDX]}"
echo "Corrida ${GITHUB_RUN_NUMBER:-?}: intento en $AD (${IDX} de ${#ADS[@]} AD)"

SUBNET_ID="$(oci network subnet list --compartment-id "$COMPARTMENT" --region "$REGION" \
  --query "data[?\"display-name\"=='$SUBNET_NAME'] | [0].id" --raw-output 2>/dev/null)"
[ -n "$SUBNET_ID" ] && [ "$SUBNET_ID" != "null" ] || { echo "No encontre la subnet $SUBNET_NAME"; exit 2; }

IMAGE_ID="$(oci compute image list --compartment-id "$COMPARTMENT" --region "$REGION" \
  --operating-system "Canonical Ubuntu" --operating-system-version "24.04" \
  --shape "VM.Standard.A1.Flex" --sort-by TIMECREATED --sort-order DESC \
  --query 'data[0].id' --raw-output 2>/dev/null)"
[ -n "$IMAGE_ID" ] && [ "$IMAGE_ID" != "null" ] || { echo "No encontre imagen Ubuntu 24.04 para A1.Flex"; exit 2; }

# Si Yserver ya existe, no crear otro. Salida 0: misión cumplida.
EXISTING="$(oci compute instance list --compartment-id "$COMPARTMENT" --region "$REGION" \
  --display-name "$NAME" 2>/dev/null \
  | jq -r '.data[] | select(."lifecycle-state" != "TERMINATED" and ."lifecycle-state" != "TERMINATING") | .id' | head -1)"
if [ -n "$EXISTING" ]; then
  IP="$(oci compute instance list-vnics --instance-id "$EXISTING" --region "$REGION" \
    --query 'data[0]."public-ip"' --raw-output 2>/dev/null)"
  echo "Yserver ya existe ($EXISTING) — IP publica: $IP"
  exit 0
fi

echo "Intento: $AD — 2 OCPU / 12 GB"
OUT="$(oci compute instance launch \
  --availability-domain "$AD" \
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
  --wait-for-state RUNNING --max-wait-seconds 600 2>&1)" && {
    ID="$(printf '%s' "$OUT" | jq -r '.data.id // empty' 2>/dev/null)"
    if [ -z "$ID" ]; then
      echo "El launch devolvio OK pero sin ID — reviso si Yserver existe."
      exit 0
    fi
    IP="$(oci compute instance list-vnics --instance-id "$ID" --region "$REGION" \
      --query 'data[0]."public-ip"' --raw-output 2>/dev/null)"
    echo "¡CREADA! Yserver en $AD — 2 OCPU / 12 GB — IP publica: $IP"
    exit 0
  }

if printf '%s' "$OUT" | grep -qi "TooManyRequests\|429"; then
  echo "Too many requests — sin pescar esta corrida, la próxima reintenta."
elif printf '%s' "$OUT" | grep -qi "Out of.*capacity\|capacity"; then
  echo "Sin capacidad en $AD para 2/12. Sigo en la próxima corrida."
else
  echo "Otro error en $AD (2/12): $(printf '%s' "$OUT" | tail -c 300)"
fi
exit 0
