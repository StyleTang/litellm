# LiteLLM ArgoCD Example: Separate API & Admin Deployments

Deploy LiteLLM as **two independent services** (API Gateway + Admin UI) using k3d and ArgoCD, demonstrating the best practice for production-grade separation.

## Why Separate API and Admin?

| Concern | Benefit |
|---|---|
| **Monitoring** | Admin UI test requests don't trigger API alarms |
| **Autoscaling** | API scales independently based on LLM traffic |
| **Security** | Admin endpoints can have stricter network policies |
| **Deployments** | Roll out UI changes without touching the API gateway |

## Architecture

```
┌──────────────────────────────────────────────────────────┐
│  k3d cluster (litellm-argocd)                            │
│                                                          │
│  ┌─────────────────────────────────┐                     │
│  │  ArgoCD  (namespace: argocd)    │  :30080 (HTTPS)     │
│  └─────────────────────────────────┘                     │
│                                                          │
│  ┌─────────────────────────────────┐                     │
│  │  litellm-shared (namespace: litellm)                  │
│  │  • ConfigMap (proxy config)     │                     │
│  │  • Secret (master key)          │                     │
│  │  • Secret (DB credentials)      │                     │
│  └─────────────────────────────────┘                     │
│       ▲                    ▲                             │
│       │                    │                             │
│  ┌────┴──────────┐   ┌────┴──────────┐                  │
│  │  litellm-api  │   │ litellm-admin │                  │
│  │  (Helm)       │   │  (Helm)       │                  │
│  │  :30040       │   │  :30041       │                  │
│  │  API only     │   │  UI + mgmt    │                  │
│  │  No migrations│   │  Runs DB      │                  │
│  └───────────────┘   │  migrations   │                  │
│                      └───────────────┘                  │
│                             │                            │
└─────────────────────────────┼────────────────────────────┘
                              │
                    ┌─────────▼─────────┐
                    │  PostgreSQL        │
                    │  (docker-compose)  │
                    │  :5432             │
                    └───────────────────┘
```

### 3-App Pattern

1. **litellm-shared** — Plain K8s manifests: Namespace, ConfigMap, Secrets. Single source of truth for configuration shared by both releases.
2. **litellm-api** — Helm release: API Gateway (`/v1/*`). `DISABLE_ADMIN_UI=true`. No migrations.
3. **litellm-admin** — Helm release: Admin UI + management endpoints. Owns DB migrations via pre-install hook.

## Prerequisites

- [Docker Desktop](https://www.docker.com/products/docker-desktop/)
- [k3d](https://k3d.io/) (v5.x)
- [kubectl](https://kubernetes.io/docs/tasks/tools/)
- [helm](https://helm.sh/docs/intro/install/) (v3.x)

## Quick Start

```bash
# 1. Start everything
./bootstrap.sh

# 2. When done, tear it all down
./teardown.sh
```

`bootstrap.sh` does the following:
1. Creates a k3d cluster with port mappings
2. Starts PostgreSQL via docker-compose
3. Installs ArgoCD into the cluster
4. Deploys shared resources (ConfigMap, Secrets)
5. Deploys litellm-admin (runs DB migrations first)
6. Deploys litellm-api
7. Patches services for specific NodePorts
8. Runs health checks

## Endpoints

| Service | URL | Notes |
|---|---|---|
| ArgoCD UI | https://localhost:30080 | Username: `admin`, password printed by bootstrap.sh |
| LiteLLM API | http://localhost:30040 | API Gateway |
| LiteLLM Admin | http://localhost:30041/ui | Admin Dashboard |
| PostgreSQL | localhost:5432 | `litellm` / `llmproxy` / `dbpassword9090` |

## Test the API

```bash
# Health check
curl http://localhost:30040/health/liveliness

# Chat completion (using fake test model)
curl http://localhost:30040/v1/chat/completions \
  -H 'Authorization: Bearer sk-litellm-argocd-test-key-1234' \
  -H 'Content-Type: application/json' \
  -d '{
    "model": "fake-openai-endpoint",
    "messages": [{"role": "user", "content": "hello"}]
  }'
```

## Adapting for Production with ArgoCD

The `argocd-apps/` directory contains ArgoCD Application manifests as **reference templates**. For production:

1. Push your config to a git repo
2. Update `repoURL` and `targetRevision` in each Application manifest
3. Switch admin migration hooks from Helm to ArgoCD:
   ```yaml
   # values-admin.yaml
   migrationJob:
     hooks:
       argocd:
         enabled: true   # ArgoCD PreSync hook
       helm:
         enabled: false
   ```
4. Apply the ArgoCD Application manifests:
   ```bash
   kubectl apply -f argocd-apps/
   ```

## File Structure

```
deploy/argocd_example/
├── bootstrap.sh              # One-command setup
├── teardown.sh               # One-command cleanup
├── docker-compose.yaml       # PostgreSQL
├── k3d-config.yaml           # k3d cluster config
├── litellm-shared/
│   └── manifests.yaml        # Namespace, ConfigMap, Secrets
├── helm-values/
│   ├── values-api.yaml       # API-only Helm values
│   └── values-admin.yaml     # Admin+mgmt Helm values
├── argocd-apps/              # ArgoCD Application manifests (production reference)
│   ├── litellm-shared.yaml
│   ├── litellm-api.yaml
│   └── litellm-admin.yaml
└── README.md                 # This file
```

## Troubleshooting

```bash
# Check pod status
kubectl -n litellm get pods

# Check pod logs
kubectl -n litellm logs -l app.kubernetes.io/instance=litellm-api --tail=50
kubectl -n litellm logs -l app.kubernetes.io/instance=litellm-admin --tail=50

# Check migration job
kubectl -n litellm get jobs
kubectl -n litellm logs job/litellm-admin-migrations

# Check services
kubectl -n litellm get svc

# ArgoCD password
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d

# Re-run bootstrap (idempotent — deletes old cluster first)
./bootstrap.sh
```
