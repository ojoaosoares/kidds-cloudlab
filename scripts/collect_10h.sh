#!/usr/bin/env bash
# Orquestrador de coleta estendida (ate 10h) no kidds-cloudlab.
# 1) Aguarda coleta atual (se houver) terminar;
# 2) Executa rodadas complementares (janelas longas 25s, stealth baixa concorrencia, benigno variado, QUIC extra)
#    ate atingir HOURS_LIMIT (padrao 10h) ou disco livre < MIN_FREE_GB (padrao 5 GB).
set -euo pipefail

cd "$(dirname "$0")/.."

CLIENT_HOST="${CLIENT_HOST:-jsoares@clnode117.clemson.cloudlab.us}"
ATTACKER_HOST="${ATTACKER_HOST:-jsoares@clnode104.clemson.cloudlab.us}"
KIDDS_HOST="${KIDDS_HOST:-jsoares@clnode100.clemson.cloudlab.us}"
SERVER_HOST="${SERVER_HOST:-jsoares@clnode123.clemson.cloudlab.us}"
SSH_OPTS="${SSH_OPTS:--o ProxyJump=none -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=10}"

HOURS_LIMIT="${HOURS_LIMIT:-10}"
MIN_FREE_GB="${MIN_FREE_GB:-5}"
BASE_OUT="${BASE_OUT:-/home/soares/Documents/Github/kidds-cloudlab/datasets/slow_10h_clemson}"
LOG_FILE="${BASE_OUT}/collect_10h.log"

mkdir -p "$BASE_OUT"
exec >>"$LOG_FILE" 2>&1

START_TS=$(date +%s)
END_TS=$((START_TS + HOURS_LIMIT * 3600))

echo "=== [$(date -Is)] Inicio orquestrador 10h (limite=${HOURS_LIMIT}h, min_free=${MIN_FREE_GB}GB) ==="

# 1) Se ja ha uma coleta em andamento, aguarda finalizar sem interromper
while pgrep -f "[c]ollect_slow_dataset.sh" >/dev/null 2>&1; do
  echo "[$(date -Is)] Coleta inicial ainda rodando; aguardando 60s..."
  sleep 60
done

check_budget() {
  local now free_kb min_kb
  now=$(date +%s)
  if [ "$now" -ge "$END_TS" ]; then
    echo "[$(date -Is)] Limite de ${HOURS_LIMIT}h atingido. Encerrando."
    return 1
  fi
  free_kb=$(df -Pk "$BASE_OUT" | awk 'NR==2{print $4}')
  min_kb=$((MIN_FREE_GB * 1024 * 1024))
  if [ "$free_kb" -lt "$min_kb" ]; then
    echo "[$(date -Is)] Disco livre abaixo de ${MIN_FREE_GB}GB ($((free_kb/1024))MB). Encerrando."
    return 1
  fi
  return 0
}

run_round() {
  local rname="$1" dur_ben="$2" dur_atk="$3" max_pkts="$4"
  check_budget || return 1
  echo "=== [$(date -Is)] Iniciando $rname (DUR_BEN=$dur_ben DUR_ATK=$dur_atk MAX_PKTS=$max_pkts) ==="
  CLIENT_HOST="$CLIENT_HOST" \
  ATTACKER_HOST="$ATTACKER_HOST" \
  KIDDS_HOST="$KIDDS_HOST" \
  SERVER_HOST="$SERVER_HOST" \
  SSH_OPTS="$SSH_OPTS" \
  DUR_BEN="$dur_ben" \
  DUR_ATK="$dur_atk" \
  MAX_PKTS="$max_pkts" \
  OUT_DIR="${BASE_OUT}/${rname}" \
  ./scripts/collect_slow_dataset.sh || echo "[$(date -Is)] AVISO: $rname terminou com erro (continuando)"
}

ROUND=2
while check_budget; do
  case $((ROUND % 3)) in
    2)
      # Rodada janelas longas (25s): captura janelas completas de 25-30s e IATs longos
      run_round "round_${ROUND}_long25s" 25 25 30000 || break
      ;;
    0)
      # Rodada padrao (15s) com mais densidade
      run_round "round_${ROUND}_std15s" 15 15 30000 || break
      ;;
    1)
      # Rodada rapida (10s) para maximizar diversidade de capturas
      run_round "round_${ROUND}_fast10s" 10 10 25000 || break
      ;;
  esac
  ROUND=$((ROUND + 1))
done

echo "=== [$(date -Is)] Orquestrador 10h finalizado ==="
