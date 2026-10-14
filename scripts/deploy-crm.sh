#!/bin/bash
# EVO-CRM Complete Deploy Automation
# Handles: Nginx, SSL (Certbot), Docker Compose, Auto-renewal
# Usage: ./deploy.sh [domain] [email] [stack]

set -euo pipefail

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# Defaults
DOMAIN="${1:-crm.jclj.com}"
EMAIL="${2:-admin@jclj.com}"
STACK="${3:-crm}"  # crm | broker-leadflow | all
VPS_USER="${VPS_USER:-ubuntu}"
VPS_HOST="${VPS_HOST:-163.176.160.211}"
SSH_KEY="${SSH_KEY:-~/.ssh/id_ed25519}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="${SCRIPT_DIR}/../config"
NGINX_DIR="${SCRIPT_DIR}/../nginx"
SSL_DIR="${SCRIPT_DIR}/../ssl"
SYSTEMD_DIR="${SCRIPT_DIR}/../systemd"

log() {
    echo -e "${GREEN}[$(date '+%Y-%m-%d %H:%M:%S')]${NC} $*"
}

warn() {
    echo -e "${YELLOW}[$(date '+%Y-%m-%d %H:%M:%S')] WARNING:${NC} $*"
}

error() {
    echo -e "${RED}[$(date '+%Y-%m-%d %H:%M:%S')] ERROR:${NC} $*" >&2
    exit 1
}

info() {
    echo -e "${BLUE}[$(date '+%Y-%m-%d %H:%M:%S')] INFO:${NC} $*"
}

run_remote() {
    ssh -i "${SSH_KEY}" -o StrictHostKeyChecking=no "${VPS_USER}@${VPS_HOST}" "sudo $*"
}

run_remote_user() {
    ssh -i "${SSH_KEY}" -o StrictHostKeyChecking=no "${VPS_USER}@${VPS_HOST}" "$*"
}

copy_to_vps() {
    local src="$1"
    local dest="$2"
    ssh -i "${SSH_KEY}" -o StrictHostKeyChecking=no "${VPS_USER}@${VPS_HOST}" "sudo tee '${dest}' > /dev/null" < "$src"
}

copy_to_vps_user() {
    local src="$1"
    local dest="$2"
    scp -i "${SSH_KEY}" -o StrictHostKeyChecking=no "$src" "${VPS_USER}@${VPS_HOST}:${dest}"
}

# Check VPS connectivity
check_vps() {
    log "Checking VPS connectivity..."
    if ! run_remote_user "echo 'VPS connection OK'"; then
        error "Cannot connect to VPS ${VPS_USER}@${VPS_HOST}"
    fi
    log "VPS connection verified"
}

# Update system and install base packages
setup_system() {
    log "Updating system packages..."
    run_remote "bash -c 'apt-get update && apt-get upgrade -y'"

    log "Installing required packages..."
    run_remote "apt-get install -y nginx certbot python3-certbot-nginx docker.io docker-compose-plugin curl jq ufw"

    # Start and enable Docker
    run_remote "systemctl enable --now docker"

    log "System packages installed"
}

# Configure Nginx for CRM stack
configure_nginx_crm() {
    log "Configuring Nginx for CRM stack..."

    # Copy CRM nginx config
    copy_to_vps "${NGINX_DIR}/crm.conf" "/etc/nginx/sites-available/crm.conf"
    run_remote "bash -c 'ln -sf /etc/nginx/sites-available/crm.conf /etc/nginx/sites-enabled/ && rm -f /etc/nginx/sites-enabled/default'"

    log "CRM Nginx config deployed"
}

# Configure Nginx for broker-leadflow stack
configure_nginx_broker() {
    log "Configuring Nginx for broker-leadflow stack..."

    copy_to_vps "${NGINX_DIR}/broker-leadflow.conf" "/etc/nginx/sites-available/broker-leadflow.conf"
    run_remote "bash -c 'ln -sf /etc/nginx/sites-available/broker-leadflow.conf /etc/nginx/sites-enabled/ && rm -f /etc/nginx/sites-enabled/default'"

    log "Broker-leadflow Nginx config deployed"
}

# Generate SSL certificates
generate_ssl() {
    local domain="$1"
    local email="$2"

    log "Generating SSL certificate for ${domain}..."

    # Stop nginx temporarily for standalone certbot
    run_remote "systemctl stop nginx" || true

    # Generate certificate using standalone mode (works without webroot)
    run_remote "certbot certonly \
        --standalone \
        --non-interactive \
        --agree-tos \
        --email ${email} \
        -d ${domain} \
        --preferred-challenges http"

    # Start nginx
    run_remote "systemctl start nginx"

    log "SSL certificate generated for ${domain}"
}

# Generate SSL with webroot (when nginx is running)
generate_ssl_webroot() {
    local domain="$1"
    local email="$2"

    log "Generating SSL certificate for ${domain} (webroot)..."

    # Ensure webroot exists
    run_remote "mkdir -p /var/www/certbot"

    run_remote "certbot certonly \
        --webroot \
        --webroot-path=/var/www/certbot \
        --non-interactive \
        --agree-tos \
        --email ${email} \
        -d ${domain} \
        --preferred-challenges http"

    log "SSL certificate generated for ${domain}"
}

# Setup auto-renewal
setup_auto_renewal() {
    log "Setting up SSL auto-renewal..."

    # Copy systemd service and timer
    copy_to_vps "${SYSTEMD_DIR}/certbot-renewal.service" "/etc/systemd/system/certbot-renewal.service"
    copy_to_vps "${SYSTEMD_DIR}/certbot-renewal.timer" "/etc/systemd/system/certbot-renewal.timer"

    run_remote "bash -c 'systemctl daemon-reload && systemctl enable --now certbot-renewal.timer'"

    # Test renewal (dry run)
    run_remote "certbot renew --dry-run"

    log "Auto-renewal configured"
}

# Deploy docker compose
deploy_docker_compose() {
    local stack="$1"
    local compose_file=""

    case "$stack" in
        crm)
            compose_file="/opt/evo-crm/docker-compose.yml"
            ;;
        broker-leadflow)
            compose_file="/home/ubuntu/projects/broker-leadflow/docker-compose.yml"
            ;;
        *)
            error "Unknown stack: $stack"
            ;;
    esac

    log "Deploying Docker Compose for ${stack}..."

    # Copy compose file if needed
    if [[ "$stack" == "crm" ]]; then
        copy_to_vps "${CONFIG_DIR}/docker-compose.optimized.yml" "/opt/evo-crm/docker-compose.yml"
        copy_to_vps "${CONFIG_DIR}/docker-compose.override.yml" "/opt/evo-crm/docker-compose.override.yml" 2>/dev/null || true
        copy_to_vps "${CONFIG_DIR}/.env.production" "/opt/evo-crm/.env" 2>/dev/null || true
    fi

    # Pull images and start
    run_remote "cd $(dirname $compose_file) && docker compose pull"
    run_remote "cd $(dirname $compose_file) && docker compose up -d"

    log "Docker Compose deployed for ${stack}"
}

# Configure firewall
configure_firewall() {
    log "Configuring firewall..."
    run_remote "bash -c \"ufw allow 'Nginx Full' && ufw allow ssh && ufw --force enable\""
    log "Firewall configured"
}

# Test deployment
test_deployment() {
    local domain="$1"

    log "Testing deployment for ${domain}..."

    # Test Nginx
    run_remote "nginx -t"

    # Test HTTPS
    sleep 3
    if run_remote "curl -f https://${domain}/health 2>/dev/null"; then
        log "Health check passed for https://${domain}"
    else
        warn "Health check failed for https://${domain} - may need DNS propagation"
    fi

    # Test SSL certificate
    local cert_info=$(run_remote "openssl x509 -in /etc/letsencrypt/live/${domain}/fullchain.pem -text -noout 2>/dev/null | grep -E '(Subject:|Not After:|DNS:)' | head -5" || echo "Certificate not found")
    info "Certificate info: ${cert_info}"

    log "Deployment tests completed"
}

# Main deployment function for CRM
deploy_crm() {
    log "=== Deploying CRM Stack ==="

    check_vps
    setup_system
    configure_nginx_crm
    generate_ssl_webroot "${DOMAIN}" "${EMAIL}"
    setup_auto_renewal
    configure_firewall
    deploy_docker_compose "crm"
    test_deployment "${DOMAIN}"

    log "CRM Stack deployment complete!"
    log "Domain: https://${DOMAIN}"
}

# Main deployment function for broker-leadflow
deploy_broker_leadflow() {
    log "=== Deploying Broker Leadflow Stack ==="

    local domain="broker-leadflow.jclj.com"
    local api_domain="api.broker-leadflow.jclj.com"
    local email="admin@jclj.com"

    check_vps
    setup_system
    configure_nginx_broker
    generate_ssl_webroot "${domain}" "${email}"
    generate_ssl_webroot "${api_domain}" "${email}"
    setup_auto_renewal
    configure_firewall
    deploy_docker_compose "broker-leadflow"
    test_deployment "${domain}"
    test_deployment "${api_domain}"

    log "Broker Leadflow Stack deployment complete!"
}

# Main
main() {
    case "$STACK" in
        crm)
            deploy_crm
            ;;
        broker-leadflow)
            deploy_broker_leadflow
            ;;
        all)
            deploy_crm
            deploy_broker_leadflow
            ;;
        *)
            error "Usage: $0 [domain] [email] [crm|broker-leadflow|all]"
            ;;
    esac
}

main "$@"