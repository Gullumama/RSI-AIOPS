# AIOps Stack — EKS Production Deployment Guide
**Namespace:** `trino` | **Version:** `3.0.0`

---

## Architecture Overview

```
Internet
    │
    ▼
[AWS LoadBalancer]
    │  port 80
    ▼
[aiops-ui  ×3]  ──────────────────────────► [aiops-agent ×1]
(React Dashboard)          port 8000          (Python Agent)
                                                   │         │
                                            port 8080   port 11434
                                                   ▼         ▼
                                             [k8sgpt]   [Ollama]
                                                   │         │
                                            port 11434       │
                                                   └────►────┘
                                                    llama3.2

All services communicate via ClusterIP (internal DNS).
Only the UI is exposed externally via LoadBalancer.
```

---

## File Structure

```
aiops-k8s/
├── 00-namespace.yaml        # trino namespace
├── 01-rbac.yaml             # ServiceAccounts + ClusterRoles + Bindings
├── 02-configmaps.yaml       # Agent config + k8sgpt config
├── 03-ollama.yaml           # Ollama Deployment + PVC + model-pull Job
├── 04-k8sgpt.yaml           # k8sgpt Deployment (serve mode)
├── 05-aiops-agent.yaml      # AIOps Agent Deployment + PVC
├── 06-aiops-ui.yaml         # UI Deployment ×3 + LoadBalancer + HPA
├── 07-network-policies.yaml # Traffic isolation rules
├── 08-pdb.yaml              # PodDisruptionBudgets
├── deploy.sh                # Ordered deployment with health checks
└── teardown.sh              # Full cleanup script
```

---

## Pre-Deployment Checklist

### 1. Update Your Image References

Before deploying, replace placeholder image names in:

**`05-aiops-agent.yaml`** (line ~55):
```yaml
image: YOUR_REGISTRY/aiops-agent:3.0.0
```

**`06-aiops-ui.yaml`** (line ~40):
```yaml
image: YOUR_REGISTRY/aiops-ui:3.0.0
```

**Options:**
- **ECR (recommended for EKS):** `123456789.dkr.ecr.ap-south-1.amazonaws.com/aiops-agent:3.0.0`
- **Docker Hub:** `youruser/aiops-agent:3.0.0`
- **GHCR:** `ghcr.io/youruser/aiops-agent:3.0.0`

### 2. StorageClass

The manifests use `gp2`. If your EKS cluster uses `gp3` (recommended):
```bash
# Check available storage classes
kubectl get storageclass

# Update in 03-ollama.yaml and 05-aiops-agent.yaml:
storageClassName: gp3
```

### 3. EKS Node Requirements

Ollama (llama3.2) needs substantial resources:

| Node Type | Min Spec | Recommended |
|-----------|----------|-------------|
| Ollama node | 4 vCPU / 8GB RAM | m5.2xlarge or c5.2xlarge |
| Agent/UI nodes | 2 vCPU / 4GB RAM | t3.medium or t3.large |

### 4. AWS Load Balancer Controller

The UI uses `type: LoadBalancer` with NLB annotations. Ensure AWS Load Balancer Controller is installed:
```bash
# Check if installed
kubectl get deployment -n kube-system aws-load-balancer-controller

# Install via Helm if missing:
# https://docs.aws.amazon.com/eks/latest/userguide/aws-load-balancer-controller.html
```

---

## Deployment Steps

### Option A: One-Command Deploy (Recommended)
```bash
chmod +x deploy.sh
./deploy.sh
```

### Option B: Manual Step-by-Step
```bash
# 1. Namespace
kubectl apply -f 00-namespace.yaml

# 2. RBAC
kubectl apply -f 01-rbac.yaml

# 3. ConfigMaps
kubectl apply -f 02-configmaps.yaml

# 4. Ollama (wait for it to be ready before proceeding)
kubectl apply -f 03-ollama.yaml
kubectl rollout status deployment/ollama -n trino --timeout=300s

# 5. Wait for model pull to complete
kubectl wait --for=condition=complete job/ollama-model-pull -n trino --timeout=600s

# 6. k8sgpt
kubectl apply -f 04-k8sgpt.yaml
kubectl rollout status deployment/k8sgpt -n trino --timeout=180s

# 7. aiops-agent
kubectl apply -f 05-aiops-agent.yaml
kubectl rollout status deployment/aiops-agent -n trino --timeout=180s

# 8. UI
kubectl apply -f 06-aiops-ui.yaml
kubectl rollout status deployment/aiops-ui -n trino --timeout=180s

# 9. Network policies + PDB
kubectl apply -f 07-network-policies.yaml
kubectl apply -f 08-pdb.yaml
```

---

## Verify Deployment

```bash
# All pods running?
kubectl get pods -n trino -o wide

# Expected output:
# NAME                           READY   STATUS    RESTARTS   AGE
# ollama-xxxx                    1/1     Running   0          5m
# k8sgpt-xxxx                    1/1     Running   0          4m
# aiops-agent-xxxx               1/1     Running   0          3m
# aiops-ui-xxxx                  1/1     Running   0          2m
# aiops-ui-yyyy                  1/1     Running   0          2m
# aiops-ui-zzzz                  1/1     Running   0          2m

# Get dashboard URL
kubectl get svc aiops-ui-service -n trino
# Look for EXTERNAL-IP column — this is your LoadBalancer hostname

# Test agent health
kubectl exec -it $(kubectl get pod -l app=aiops-agent -n trino -o name | head -1) \
  -n trino -- curl http://localhost:8000/health

# Test Ollama
kubectl exec -it $(kubectl get pod -l app=ollama -n trino -o name | head -1) \
  -n trino -- curl http://localhost:11434/api/tags
```

---

## RBAC Summary

| ServiceAccount | ClusterRole | Access |
|----------------|-------------|--------|
| `aiops-agent-sa` | `aiops-agent-clusterrole` | Read pods, events, logs, nodes, deployments cluster-wide + lease write for leader election |
| `k8sgpt-sa` | `k8sgpt-clusterrole` | Read pods, events, RBAC, ingress, metrics cluster-wide |
| `aiops-ui` | default | No k8s API access needed |
| `ollama` | default | No k8s API access needed |

---

## Internal DNS Reference

| Service | Internal DNS | Port |
|---------|-------------|------|
| Ollama | `ollama-service.trino.svc.cluster.local` | 11434 |
| k8sgpt | `k8sgpt-service.trino.svc.cluster.local` | 8080 |
| aiops-agent | `aiops-agent-service.trino.svc.cluster.local` | 8000 |
| aiops-ui | External LoadBalancer | 80 |

---

## Update Images (Rolling Update — Zero Downtime)

```bash
# Update agent
kubectl set image deployment/aiops-agent \
  aiops-agent=YOUR_REGISTRY/aiops-agent:3.1.0 -n trino

# Update UI (zero downtime — 3 replicas)
kubectl set image deployment/aiops-ui \
  aiops-ui=YOUR_REGISTRY/aiops-ui:3.1.0 -n trino

# Watch rollout
kubectl rollout status deployment/aiops-ui -n trino
```

---

## Teardown

```bash
chmod +x teardown.sh
./teardown.sh
```

---

## Common Issues

| Issue | Fix |
|-------|-----|
| Ollama pod OOMKilled | Increase memory limit in `03-ollama.yaml` to 12Gi |
| Model pull times out | `kubectl logs -l job-name=ollama-model-pull -n trino` — run job manually |
| UI can't reach agent | Check NetworkPolicy; verify `aiops-agent-service` is running |
| LoadBalancer stuck Pending | Verify AWS LB Controller is installed and IAM permissions are correct |
| k8sgpt CrashLoopBackOff | Ollama must be ready first; check `OLLAMA_BASE_URL` in ConfigMap |
