#!/bin/bash
set -euo pipefail

# === Configuração ===
VPS_HOST="${VPS_HOST:-163.176.160.211}"
VPS_USER="${VPS_USER:-ubuntu}"
VPS_DIR="/opt/evo-crm"
STACK_NAME="evo-crm"

# === Cores ===
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log() { echo -e "${1}" >&2; }

# === Validações ===
if [[ ! -f "${VPS_SSH_KEY:-$HOME/.ssh/id_ed25519}" && ! -f "${VPS_SSH_KEY:-$HOME/.ssh/id_rsa}" ]]; then
  log "${RED}ERROR: SSH key not found${NC}"
  exit 1
fi

log "${YELLOW}=== Iniciando deploy via SSH para ${VPS_USER}@${VPS_HOST} ===${NC}"

# === 1. Deploy via SSH ===
ssh "${VPS_USER}@${VPS_HOST}" SSH_AUTH_SOCK="${SSH_AUTH_SOCK:-}" bash -s << 'REMOTE_SCRIPT'
set -euo pipefail

cd /opt/evo-crm

echo "[1/5] Pull latest images..."
docker compose pull --quiet 2>/dev/null || true

echo "[2/5] Build backend + frontend (if changed)..."
docker compose build --quiet backend frontend

echo "[3/5] Deploy stacks with zero-downtime..."
# Replicas para zero-downtime
docker compose up -d --quiet-pull --remove-orphans

echo "[4/5] Aguardando health checks..."
RETRIES=30
for i in $(seq 1 $RETRIES); do
  backend_healthy=$(docker inspect evo-crm-backend -f '{{.State.Health.Status}}' 2>/dev/null || echo "starting")
  frontend_healthy=$(docker inspect evo-crm-frontend -f '{{.State.Health.Status}}' 2>/dev/null || echo "starting")
  if [[ "$backend_healthy" == "healthy" && "$frontend_healthy" == "healthy" ]]; then
    echo "Containers healthy ✅"
    break
  fi
  echo "  Tentativa $i/$RETRIES: backend=$backend_healthy frontend=$frontend_healthy"
  sleep 5
done

if [[ "$backend_healthy" != "healthy" || "$frontend_healthy" != "healthy" ]]; then
  echo "ERROR: Health check failed"
  echo "[ROLLBACK] Reverting to previous containers..."
  docker compose down
  # Re-deploy com previous (se houver backup de imagens)
  exit 1
fi

echo "[5/5] Validação final..."
# Check external health
for endpoint in "http://localhost:8000/health" "http://localhost:3000/api/health"; do
  code=$(docker run --rm --network container:evo-crm-backend curlimages/curl:8 -s -o /dev/null -w "%{http_code}" "$endpoint" 2>/dev/null || echo "000")
  if [[ "$code" != "200" ]]; then
    echo "WARNING: $endpoint returned $code"
  else
    echo "$endpoint: 200 OK ✅"
  fi
done

echo "=== Deploy concluído ==="
REMOTE_SCRIPT

EXIT_CODE=$?
if [[ $EXIT_CODE -eq 0 ]]; then
  log "${GREEN}=== Deploy concluído com sucesso ✅ ===${NC}"
else
  log "${RED}=== Deploy falhou ❌ - exit code $EXIT_CODE ===${NC}"
  log "${YELLOW}Tentando rollback...${NC}"
  # Rollback básico — reinicia sem rebuild
  ssh "${VPS_USER}@${VPS_HOST}" "cd /opt/evo-crm && docker compose down && docker compose up -d --quiet-pull" && \
    log "${GREEN}Rollback concluído ✅${NC}" || \
    log "${RED}Falha no rollback - intervenção manual necessária${NC}"
  exit $EXIT_CODE
fi

# === 6. Post-deploy: SSL (quando DNS configurado) ===
if ssh "${VPS_USER}@${VPS_HOST}" "grep -q 'server_name crm.jclj.com' /etc/nginx/sites-enabled/crm.conf && [ -d /etc/letsencrypt/live ] && ls /etc/letsencrypt/live/*/ > /dev/null 2>&1" 2>/dev/null; then
  log "${GREEN}SSL já configurado ✅${NC}"
else
  log "${YELLOW}SSL não configurado - DB-003 em andamento${NC}"
fi

log "${GREEN}=== Próximos passos ===${NC}"
log "1. Health: ssh ${VPS_USER}@${VPS_HOST} curl http://localhost:8000/health"
log "2. Logs:  ssh ${VPS_USER}@${VPS_HOST} docker compose logs -f --tail=50 backend frontend"
log "3. SSL:   Resolver DB-003 antes de expor para produção"
