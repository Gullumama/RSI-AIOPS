#!/bin/bash
# ============================================================
# AIOps Stack — Full EKS Deployment Script
# Namespace: trino
# Version: 3.0.0
# ============================================================

set -e

NAMESPACE="trino"
MANIFESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

log_info()    { echo -e "${BLUE}[INFO]${NC}  $1"; }
log_success() { echo -e "${GREEN}[OK]${NC}    $1"; }
log_warn()    { echo -e "${YELLOW}[WARN]${NC}  $1"; }
log_error()   { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

# ============================================================
# PRE-FLIGHT CHECKS
# ============================================================
log_info "Running pre-flight checks..."

command -v kubectl >/dev/null 2>&1 || log_error "kubectl not found. Install it first."
kubectl cluster-info >/dev/null 2>&1 || log_error "Cannot reach Kubernetes cluster. Check your kubeconfig."

CLUSTER=$(kubectl config current-context)
log_info "Deploying to cluster: ${CLUSTER}"
echo ""
read -p "⚠️  Confirm deployment to cluster '${CLUSTER}' in namespace '${NAMESPACE}'? [y/N] " confirm
[[ "$confirm" =~ ^[Yy]$ ]] || { echo "Aborted."; exit 0; }

# ============================================================
# STEP 1: NAMESPACE
# ============================================================
log_info "Step 1/8 — Creating namespace..."
kubectl apply -f "${MANIFESTS_DIR}/00-namespace.yaml"
log_success "Namespace '${NAMESPACE}' ready"

# ============================================================
# STEP 2: RBAC
# ============================================================
log_info "Step 2/8 — Applying RBAC (ServiceAccounts, ClusterRoles, Bindings)..."
kubectl apply -f "${MANIFESTS_DIR}/01-rbac.yaml"
log_success "RBAC applied"

# ============================================================
# STEP 3: CONFIGMAPS
# ============================================================
log_info "Step 3/8 — Applying ConfigMaps..."
kubectl apply -f "${MANIFESTS_DIR}/02-configmaps.yaml"
log_success "ConfigMaps applied"

# ============================================================
# STEP 4: OLLAMA (deploy first — others depend on it)
# ============================================================
log_info "Step 4/8 — Deploying Ollama (LLM backend)..."
kubectl apply -f "${MANIFESTS_DIR}/03-ollama.yaml"

log_info "Waiting for Ollama to be Ready (this may take 2-3 mins on first pull)..."
kubectl rollout status deployment/ollama -n "${NAMESPACE}" --timeout=300s
log_success "Ollama is running"

log_info "Triggering llama3.2 model pull job..."
kubectl wait --for=condition=complete job/ollama-model-pull -n "${NAMESPACE}" --timeout=600s 2>/dev/null || \
  log_warn "Model pull job still running. Monitor with: kubectl logs -l job-name=ollama-model-pull -n ${NAMESPACE}"

# ============================================================
# STEP 5: k8sgpt
# ============================================================
log_info "Step 5/8 — Deploying k8sgpt..."
kubectl apply -f "${MANIFESTS_DIR}/04-k8sgpt.yaml"
kubectl rollout status deployment/k8sgpt -n "${NAMESPACE}" --timeout=180s
log_success "k8sgpt is running"

# ============================================================
# STEP 6: AIOps Agent
# ============================================================
log_info "Step 6/8 — Deploying aiops-agent..."
kubectl apply -f "${MANIFESTS_DIR}/05-aiops-agent.yaml"
kubectl rollout status deployment/aiops-agent -n "${NAMESPACE}" --timeout=180s
log_success "aiops-agent is running"

# ============================================================
# STEP 7: AIOps UI
# ============================================================
log_info "Step 7/8 — Deploying aiops-ui (3 replicas)..."
kubectl apply -f "${MANIFESTS_DIR}/06-aiops-ui.yaml"
kubectl rollout status deployment/aiops-ui -n "${NAMESPACE}" --timeout=180s
log_success "aiops-ui is running (3 replicas)"

# ============================================================
# STEP 8: Network Policies + PDB
# ============================================================
log_info "Step 8/8 — Applying NetworkPolicies and PodDisruptionBudgets..."
kubectl apply -f "${MANIFESTS_DIR}/07-network-policies.yaml"
kubectl apply -f "${MANIFESTS_DIR}/08-pdb.yaml"
log_success "Network policies and PDBs applied"

# ============================================================
# FINAL STATUS REPORT
# ============================================================
echo ""
echo "========================================================"
echo "              AIOPS STACK — DEPLOYMENT COMPLETE"
echo "========================================================"
echo ""

log_info "Pod status in namespace '${NAMESPACE}':"
kubectl get pods -n "${NAMESPACE}" -o wide
echo ""

log_info "Services:"
kubectl get svc -n "${NAMESPACE}"
echo ""

# Get the external LoadBalancer URL
UI_LB=$(kubectl get svc aiops-ui-service -n "${NAMESPACE}" \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || echo "PENDING")

if [ "${UI_LB}" == "PENDING" ] || [ -z "${UI_LB}" ]; then
  log_warn "LoadBalancer is still provisioning. Run this to get the URL when ready:"
  echo "  kubectl get svc aiops-ui-service -n ${NAMESPACE} -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'"
else
  echo ""
  log_success "Dashboard URL: http://${UI_LB}"
fi

echo ""
echo "========================================================"
echo "USEFUL COMMANDS:"
echo ""
echo "  Watch all pods:        kubectl get pods -n ${NAMESPACE} -w"
echo "  Agent logs:            kubectl logs -l app=aiops-agent -n ${NAMESPACE} -f"
echo "  UI logs:               kubectl logs -l app=aiops-ui -n ${NAMESPACE} -f"
echo "  k8sgpt logs:           kubectl logs -l app=k8sgpt -n ${NAMESPACE} -f"
echo "  Ollama logs:           kubectl logs -l app=ollama -n ${NAMESPACE} -f"
echo "  Describe agent:        kubectl describe deployment aiops-agent -n ${NAMESPACE}"
echo "  HPA status:            kubectl get hpa -n ${NAMESPACE}"
echo "  PDB status:            kubectl get pdb -n ${NAMESPACE}"
echo "========================================================"
