#!/usr/bin/env bash
# teardown.sh — Remove k3d cluster and docker-compose services
#
# Usage: ./teardown.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER_NAME="litellm-argocd"

RED='\033[0;31m'
GREEN='\033[0;32m'
NC='\033[0m'

log() { echo -e "${GREEN}[INFO]${NC} $*"; }
err() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

log "Tearing down LiteLLM ArgoCD example..."

# 1. Delete k3d cluster (also removes the k3d docker network)
if k3d cluster list 2>/dev/null | grep -q "$CLUSTER_NAME"; then
  log "Deleting k3d cluster '$CLUSTER_NAME'..."
  k3d cluster delete "$CLUSTER_NAME"
  log "Cluster deleted"
else
  log "Cluster '$CLUSTER_NAME' not found — skipping"
fi

# 2. Stop docker-compose services (PostgreSQL)
log "Stopping docker-compose services..."
docker compose -f "${SCRIPT_DIR}/docker-compose.yaml" down -v 2>/dev/null || true
log "Docker-compose services stopped"

# 3. Clean up any remaining docker volumes
docker volume rm litellm_argocd_postgres_data 2>/dev/null || true

echo ""
log "Teardown complete!"
