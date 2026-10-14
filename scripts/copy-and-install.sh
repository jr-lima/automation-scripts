#!/bin/bash
# VPS Deploy Automation - Copy files and install skills
# Usage: ./copy-and-install.sh

set -euo pipefail

VPS_USER="${VPS_USER:-root}"
VPS_HOST="${VPS_HOST:-vps.example.com}"
SSH_KEY="${SSH_KEY:-~/.ssh/id_rsa}"
CRM_DIR="/home/jclj/crm-backend"
DEPLOY_DIR="/opt/crm"
SKILLS_DIR="/opt/maestri/skills"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

error() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ERROR: $*" >&2
    exit 1
}

run_remote() {
    ssh -i "${SSH_KEY}" -o StrictHostKeyChecking=no "${VPS_USER}@${VPS_HOST}" "$@"
}

copy_to_vps() {
    scp -i "${SSH_KEY}" -o StrictHostKeyChecking=no -r "$1" "${VPS_USER}@${VPS_HOST}:$2"
}

# 1. Create deployment directory structure
log "Creating deployment directory structure..."
run_remote "mkdir -p ${DEPLOY_DIR}/{crm,skills,db,scripts,logs}"

# 2. Copy CRM backend source
log "Copying CRM backend source..."
copy_to_vps "${CRM_DIR}" "${DEPLOY_DIR}/"

# 3. Copy database migrations
log "Copying database migrations..."
copy_to_vps "${CRM_DIR}/alembic" "${DEPLOY_DIR}/db/"

# 4. Copy docker files
log "Copying Docker configuration..."
copy_to_vps "${CRM_DIR}/Dockerfile" "${DEPLOY_DIR}/crm/"
copy_to_vps "${CRM_DIR}/docker-compose.yml" "${DEPLOY_DIR}/crm/" 2>/dev/null || true
copy_to_vps "${CRM_DIR}/pyproject.toml" "${DEPLOY_DIR}/crm/"
copy_to_vps "${CRM_DIR}/poetry.lock" "${DEPLOY_DIR}/crm/" 2>/dev/null || true

# 5. Copy environment file template
log "Copying environment template..."
copy_to_vps "${SCRIPT_DIR}/../config/.env.production.template" "${DEPLOY_DIR}/crm/.env" 2>/dev/null || true

# 6. Create production docker-compose.yml
log "Creating production docker-compose.yml..."
cat > /tmp/docker-compose.prod.yml << 'EOF'
version: '3.8'

services:
  postgres:
    image: postgres:16-alpine
    container_name: crm-postgres
    environment:
      POSTGRES_DB: ${DB_NAME:-crm}
      POSTGRES_USER: ${DB_USER:-postgres}
      POSTGRES_PASSWORD: ${DB_PASSWORD}
    volumes:
      - postgres_data:/var/lib/postgresql/data
      - ./db/init:/docker-entrypoint-initdb.d
    networks:
      - crm-network
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U ${DB_USER:-postgres}"]
      interval: 10s
      timeout: 5s
      retries: 5
    restart: unless-stopped

  redis:
    image: redis:7-alpine
    container_name: crm-redis
    command: redis-server --appendonly yes --maxmemory 256mb --maxmemory-policy allkeys-lru
    volumes:
      - redis_data:/data
    networks:
      - crm-network
    healthcheck:
      test: ["CMD", "redis-cli", "ping"]
      interval: 10s
      timeout: 5s
      retries: 5
    restart: unless-stopped

  crm-backend:
    build:
      context: .
      dockerfile: Dockerfile
      target: production
    container_name: crm-backend
    environment:
      - DATABASE_URL=postgresql+asyncpg://${DB_USER:-postgres}:${DB_PASSWORD}@postgres:5432/${DB_NAME:-crm}
      - REDIS_URL=redis://redis:6379/0
      - EVOLUTION_WHATSAPP_URL=http://evolution-api:8080
      - EVOLUTION_WHATSAPP_API_KEY=${EVOLUTION_API_KEY}
      - EVOLUTION_WHATSAPP_INSTANCE=crm-imobiliario
      - JWT_SECRET_KEY=${JWT_SECRET_KEY}
      - APP_ENV=production
      - DEBUG=false
    depends_on:
      postgres:
        condition: service_healthy
      redis:
        condition: service_healthy
    networks:
      - crm-network
    healthcheck:
      test: ["CMD", "curl", "-f", "http://localhost:8000/health"]
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 40s
    restart: unless-stopped
    deploy:
      resources:
        limits:
          cpus: '2'
          memory: 1G
        reservations:
          cpus: '1'
          memory: 512M

  evolution-api:
    image: atendai/evolution-api:v1.7.0
    container_name: evolution-api
    environment:
      - SERVER_URL=http://localhost:8080
      - DATABASE_CONNECTION_URI=postgresql://${DB_USER:-postgres}:${DB_PASSWORD}@postgres:5432/${DB_NAME:-crm}
      - REDIS_URI=redis://redis:6379/1
      - AUTHENTICATION_API_KEY=${EVOLUTION_API_KEY}
      - LOG_LEVEL=INFO
      - CORS_ORIGIN=*
      - DEL_INSTANCE_ON_STARTUP=false
    ports:
      - "8080:8080"
    depends_on:
      postgres:
        condition: service_healthy
      redis:
        condition: service_healthy
    networks:
      - crm-network
    volumes:
      - evolution_data:/evolution/instances
    healthcheck:
      test: ["CMD", "curl", "-f", "http://localhost:8080/manager/health"]
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 60s
    restart: unless-stopped
    deploy:
      resources:
        limits:
          cpus: '2'
          memory: 2G
        reservations:
          cpus: '1'
          memory: 1G

  nginx:
    image: nginx:alpine
    container_name: crm-nginx
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ./nginx/crm.conf:/etc/nginx/conf.d/default.conf:ro
      - /etc/letsencrypt:/etc/letsencrypt:ro
      - /var/www/crm:/var/www/crm:ro
    depends_on:
      - crm-backend
      - evolution-api
    networks:
      - crm-network
    restart: unless-stopped

volumes:
  postgres_data:
  redis_data:
  evolution_data:

networks:
  crm-network:
    driver: bridge
EOF

copy_to_vps "/tmp/docker-compose.prod.yml" "${DEPLOY_DIR}/crm/docker-compose.yml"

# 7. Copy skills if they exist
log "Checking for skills to install..."
if [ -d "${SKILLS_DIR}" ]; then
    log "Copying Maestri skills..."
    copy_to_vps "${SKILLS_DIR}" "${DEPLOY_DIR}/"
else
    log "No skills directory found at ${SKILLS_DIR}, skipping..."
fi

# 8. Set permissions
log "Setting permissions..."
run_remote "chown -R 1000:1000 ${DEPLOY_DIR} && chmod +x ${DEPLOY_DIR}/scripts/*.sh 2>/dev/null || true"

log "File copy and skill installation complete!"