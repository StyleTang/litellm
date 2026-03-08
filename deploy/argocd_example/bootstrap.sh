#!/usr/bin/env bash
# bootstrap.sh — Create k3d cluster, install ArgoCD, deploy LiteLLM API + Admin
#
# Prerequisites: docker, k3d, kubectl, helm
# Usage: ./bootstrap.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER_NAME="litellm-argocd"
NAMESPACE="litellm"
ARGOCD_NS="argocd"
CHART_DIR="${SCRIPT_DIR}/../charts/litellm-helm"
ARGOCD_VERSION="v2.13.3"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

log()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()  { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# ── 0. Preflight checks ───────────────────────────────────────────────────────
check_prereqs() {
  local missing=()
  for cmd in docker k3d kubectl helm; do
    command -v "$cmd" &>/dev/null || missing+=("$cmd")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    err "Missing required tools: ${missing[*]}"
    exit 1
  fi
  if ! docker info &>/dev/null; then
    err "Docker daemon is not running"
    exit 1
  fi
  log "All prerequisites satisfied"
}

# ── 1. Create k3d cluster ─────────────────────────────────────────────────────
create_cluster() {
  if k3d cluster list 2>/dev/null | grep -q "$CLUSTER_NAME"; then
    warn "Cluster '$CLUSTER_NAME' already exists — deleting first"
    k3d cluster delete "$CLUSTER_NAME" 2>/dev/null || true
    sleep 3
  fi
  log "Creating k3d cluster '$CLUSTER_NAME'..."
  k3d cluster create --config "${SCRIPT_DIR}/k3d-config.yaml"
  log "Waiting for cluster nodes to be ready..."
  kubectl wait --for=condition=Ready nodes --all --timeout=120s
  log "Cluster '$CLUSTER_NAME' is ready"
}

# ── 2. Start PostgreSQL via docker-compose ─────────────────────────────────────
start_postgres() {
  log "Starting PostgreSQL via docker-compose..."
  # The k3d network must exist before docker-compose can attach to it
  if ! docker network ls --format '{{.Name}}' | grep -q "^k3d-${CLUSTER_NAME}$"; then
    err "k3d network 'k3d-${CLUSTER_NAME}' not found — cluster creation may have failed"
    exit 1
  fi
  docker compose -f "${SCRIPT_DIR}/docker-compose.yaml" up -d
  log "Waiting for PostgreSQL to be ready..."
  local retries=30
  while ! docker exec litellm_argocd_db pg_isready -d litellm -U llmproxy &>/dev/null; do
    retries=$((retries - 1))
    if [[ $retries -le 0 ]]; then
      err "PostgreSQL failed to become ready"
      exit 1
    fi
    sleep 1
  done
  log "PostgreSQL is ready"
}

# ── 3. Install ArgoCD ─────────────────────────────────────────────────────────
install_argocd() {
  log "Installing ArgoCD ${ARGOCD_VERSION}..."
  kubectl create namespace "$ARGOCD_NS" --dry-run=client -o yaml | kubectl apply -f -
  kubectl apply -n "$ARGOCD_NS" \
    -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml"

  log "Waiting for ArgoCD server to be ready (this may take 1-2 minutes)..."
  kubectl -n "$ARGOCD_NS" rollout status deployment/argocd-server --timeout=180s
  kubectl -n "$ARGOCD_NS" rollout status deployment/argocd-repo-server --timeout=180s

  # Expose ArgoCD UI via NodePort on 30080
  kubectl -n "$ARGOCD_NS" patch svc argocd-server \
    --type='json' \
    -p='[
      {"op":"replace","path":"/spec/type","value":"NodePort"},
      {"op":"replace","path":"/spec/ports/0/nodePort","value":30080}
    ]'

  # Get ArgoCD admin password
  local argocd_pw
  argocd_pw=$(kubectl -n "$ARGOCD_NS" get secret argocd-initial-admin-secret \
    -o jsonpath='{.data.password}' | base64 -d)
  log "ArgoCD admin password: ${argocd_pw}"
  log "ArgoCD UI: https://localhost:30080 (accept self-signed cert)"
}

# ── 4. Deploy LiteLLM shared resources ────────────────────────────────────────
deploy_shared() {
  log "Deploying shared resources (namespace, configmap, secrets)..."
  kubectl apply -f "${SCRIPT_DIR}/litellm-shared/manifests.yaml"
  log "Shared resources deployed to namespace '$NAMESPACE'"
}

# ── 5. Build Helm chart dependencies ──────────────────────────────────────────
build_chart() {
  log "Building Helm chart dependencies..."
  if [[ ! -d "$CHART_DIR" ]]; then
    err "Helm chart not found at $CHART_DIR"
    exit 1
  fi
  helm dependency build "$CHART_DIR" 2>/dev/null || {
    warn "Helm dependency build had warnings (non-critical if db.deployStandalone=false)"
  }
}

# ── 6. Deploy LiteLLM Admin (runs migrations first) ──────────────────────────
deploy_admin() {
  log "Deploying litellm-admin (with DB migrations)..."
  helm upgrade --install litellm-admin "$CHART_DIR" \
    --namespace "$NAMESPACE" \
    --values "${SCRIPT_DIR}/helm-values/values-admin.yaml" \
    --timeout 300s \
    --wait

  # Patch service to use specific NodePort 30041
  kubectl -n "$NAMESPACE" patch svc litellm-admin \
    --type='json' \
    -p='[{"op":"replace","path":"/spec/ports/0/nodePort","value":30041}]'
  log "litellm-admin deployed (NodePort 30041)"
}

# ── 7. Deploy LiteLLM API ────────────────────────────────────────────────────
deploy_api() {
  log "Deploying litellm-api..."
  helm upgrade --install litellm-api "$CHART_DIR" \
    --namespace "$NAMESPACE" \
    --values "${SCRIPT_DIR}/helm-values/values-api.yaml" \
    --timeout 300s \
    --wait

  # Patch service to use specific NodePort 30040
  kubectl -n "$NAMESPACE" patch svc litellm-api \
    --type='json' \
    -p='[{"op":"replace","path":"/spec/ports/0/nodePort","value":30040}]'
  log "litellm-api deployed (NodePort 30040)"
}

# ── 8. Register apps in ArgoCD (for visibility) ──────────────────────────────
register_argocd_apps() {
  log "Registering deployments as ArgoCD applications (for dashboard visibility)..."

  # Create ArgoCD Application CRDs so they appear in the ArgoCD dashboard.
  # These use the "directory" or "helm" source type pointing at the existing
  # resources. Since we deployed via helm directly, ArgoCD will adopt/monitor them.
  #
  # For a real production setup, you'd point these at your git repo.
  # Here we create minimal Application objects just for ArgoCD UI visibility.

  kubectl apply -f - <<'EOF'
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: litellm-shared
  namespace: argocd
spec:
  project: default
  source:
    repoURL: https://github.com/placeholder/litellm.git
    targetRevision: HEAD
    path: deploy/argocd_example/litellm-shared
  destination:
    server: https://kubernetes.default.svc
    namespace: litellm
  syncPolicy:
    syncOptions:
      - CreateNamespace=true
EOF

  log "ArgoCD applications registered (visible in dashboard)"
}

# ── 9. Verify deployment ─────────────────────────────────────────────────────
verify() {
  log "Verifying deployments..."
  echo ""

  # Check pods
  log "Pod status:"
  kubectl -n "$NAMESPACE" get pods -o wide
  echo ""

  # Check services
  log "Service status:"
  kubectl -n "$NAMESPACE" get svc
  echo ""

  # Wait for pods to be ready
  log "Waiting for litellm-admin pod to be ready..."
  kubectl -n "$NAMESPACE" wait --for=condition=Ready pod \
    -l app.kubernetes.io/instance=litellm-admin \
    --timeout=180s 2>/dev/null || warn "litellm-admin pod not ready yet"

  log "Waiting for litellm-api pod to be ready..."
  kubectl -n "$NAMESPACE" wait --for=condition=Ready pod \
    -l app.kubernetes.io/instance=litellm-api \
    --timeout=180s 2>/dev/null || warn "litellm-api pod not ready yet"

  # Health checks
  echo ""
  log "Running health checks..."
  sleep 5 # give services a moment after ready

  local api_health admin_health
  api_health=$(curl -s -o /dev/null -w "%{http_code}" "http://localhost:30040/health/liveliness" 2>/dev/null || echo "000")
  admin_health=$(curl -s -o /dev/null -w "%{http_code}" "http://localhost:30041/health/liveliness" 2>/dev/null || echo "000")

  if [[ "$api_health" == "200" ]]; then
    log "✅ LiteLLM API health check: OK (HTTP $api_health)"
  else
    warn "❌ LiteLLM API health check: FAILED (HTTP $api_health)"
  fi

  if [[ "$admin_health" == "200" ]]; then
    log "✅ LiteLLM Admin health check: OK (HTTP $admin_health)"
  else
    warn "❌ LiteLLM Admin health check: FAILED (HTTP $admin_health)"
  fi
}

# ── 10. Print summary ─────────────────────────────────────────────────────────
print_summary() {
  local argocd_pw
  argocd_pw=$(kubectl -n "$ARGOCD_NS" get secret argocd-initial-admin-secret \
    -o jsonpath='{.data.password}' 2>/dev/null | base64 -d || echo "unknown")

  echo ""
  echo "═══════════════════════════════════════════════════════════════"
  echo "  LiteLLM ArgoCD Example — Deployment Complete"
  echo "═══════════════════════════════════════════════════════════════"
  echo ""
  echo "  ArgoCD UI:       https://localhost:30080"
  echo "    Username:      admin"
  echo "    Password:      ${argocd_pw}"
  echo ""
  echo "  LiteLLM API:     http://localhost:30040"
  echo "  LiteLLM Admin:   http://localhost:30041/ui"
  echo "    Master Key:    sk-litellm-argocd-test-key-1234"
  echo ""
  echo "  Test API:"
  echo "    curl http://localhost:30040/health/liveliness"
  echo "    curl http://localhost:30040/v1/chat/completions \\"
  echo "      -H 'Authorization: Bearer sk-litellm-argocd-test-key-1234' \\"
  echo "      -H 'Content-Type: application/json' \\"
  echo "      -d '{\"model\":\"fake-openai-endpoint\",\"messages\":[{\"role\":\"user\",\"content\":\"hello\"}]}'"
  echo ""
  echo "  Test Admin:"
  echo "    curl http://localhost:30041/health/liveliness"
  echo ""
  echo "  Teardown:"
  echo "    ./teardown.sh"
  echo ""
  echo "═══════════════════════════════════════════════════════════════"
}

# ── Main ──────────────────────────────────────────────────────────────────────
main() {
  log "Starting LiteLLM ArgoCD example deployment..."
  echo ""
  check_prereqs
  create_cluster
  start_postgres
  install_argocd
  deploy_shared
  build_chart
  deploy_admin  # runs migrations first
  deploy_api
  register_argocd_apps
  verify
  print_summary
}

main "$@"
