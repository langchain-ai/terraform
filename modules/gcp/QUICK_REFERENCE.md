---
title: "Quick Reference"
description: "Essential commands and shortcuts for managing a LangSmith deployment on GCP."
provider: "gcp"
type: "reference"
---

# LangSmith on GCP — Quick Reference

All commands run from `modules/gcp/`. Run `make help` to see all targets.

---

## Deployment Overview

| Pass | What gets deployed | Command |
|------|-------------------|---------|
| **1** | VPC + GKE + Cloud SQL + Memorystore + GCS + IAM + cert-manager + KEDA + Envoy Gateway | `make apply` |
| **1.5** | Cluster credentials | `make kubeconfig` |
| **2** | LangSmith base — frontend, backend, ingest, queue, clickhouse | `make init-values && make deploy` |
| **3** | LangSmith Deployments — host-backend, listener, operator (optional LGP) | `make apply && make init-values && make deploy` |
| **4** | Fleet standalone — api-server, queue, tool-server, trigger-server (chart v0.15+, no LGP required) | `make apply && make init-values && make deploy` |
| **5** | Standalone Polly + Insights — dedicated api-server + queue each (chart v0.15+, no LGP required) | `make apply && make init-values && make deploy` |

Each pass builds on the previous. Verify pods are healthy before enabling the next pass.

---

## First-Time Setup

```bash
cd modules/gcp

# Interactive wizard — generates terraform.tfvars from guided prompts
make quickstart

# Set up secrets in Secret Manager (auto-generates passwords + Fernet keys)
# Must be sourced so it can export TF_VAR_* into your shell
source infra/scripts/setup-env.sh

# Verify secrets are stored correctly
make secrets        # → infra/scripts/manage-secrets.sh validate

# Deploy infrastructure
make init
make plan
make apply

# Generate Helm values from Terraform outputs
make init-values    # → helm/scripts/init-values.sh

# Deploy LangSmith
make deploy         # → helm/scripts/deploy.sh

# Check the running install. It sends no trace, so send one yourself afterward.
make test-e2e       # → helm/scripts/test-e2e.sh
```

---

## Day-2 Operations

```bash
# Check deployment state and get next-step guidance
make status              # full check
make status-quick        # skip Secret Manager and K8s queries

# Smoke-test the running install (read-only; exits 1 when a check fails).
# It covers the workloads, autoscalers, Gateway, DNS, certificate, API, ClickHouse, and web page.
# It sends no trace, so send one yourself to check the storage bucket.
make test-e2e
# With a proxy or your own ingress in front, or a certificate from a private CA:
LANGSMITH_URL=https://langsmith.example.com make test-e2e
CURL_CA_BUNDLE=/path/to/ca.pem make test-e2e
# With tls_certificate_source = "letsencrypt", expect a warning that http:// also serves LangSmith.
# With tls_certificate_source = "none", expect a warning that the install is not finished.
# With gateway_load_balancer_type = "internal", run it from inside the VPC.

# Re-deploy after changing Helm values or upgrading chart version
make deploy

# Re-generate Helm values after Terraform changes
make init-values

# Manage Secret Manager secrets interactively
make secrets             # list/get/set/validate/delete

# Update kubeconfig for the GKE cluster
make kubeconfig
```

---

## Enable Optional Addons

Set the feature flags in `terraform.tfvars`, then `make init-values && make deploy`. `init-values.sh` copies the matching example file into `helm/values/` automatically.

```hcl
# terraform.tfvars

# LangGraph Platform (optional — not required for Fleet, Polly, or Insights in v0.15+)
enable_deployments = true

# Chart v0.15+ standalone addons (do NOT require enable_deployments)
enable_fleet               = true   # standalone Agent Builder (replaces enable_agent_builder)
enable_standalone_polly    = true   # standalone Polly        (replaces enable_polly)
enable_standalone_insights = true   # standalone Insights     (replaces enable_insights)

# Usage telemetry (optional)
enable_usage_telemetry = true
```

> **Chart 0.16:** `config.polly.*` and `config.insights.*` are rejected outright — the chart fails the release if either key is present at all. `config.agentBuilder.*` still gates the Agent Builder UI and its tool/trigger servers, but no longer deploys an agent runtime. Use the standalone flags above.

To add an addon after initial install, set its flag in `terraform.tfvars`, then write the values again. Do not copy example files into `helm/values/`: `make init-values` and `make deploy` stop on a copied feature file.

```bash
make apply         # the addon's databases and secrets
make init-values   # merges the addon's example into langsmith-values-overrides.yaml
make deploy
```

Put your own value changes in `helm/values/langsmith-values-local.yaml`, then run `make init-values`. See [Helm values](README.md#helm-values).

## Sizing Profiles

Set `sizing_profile` in `terraform.tfvars` before running `make init-values`:

```hcl
sizing_profile = "production"   # default | minimum | dev | production | production-large
```

| Profile | When to use |
|---|---|
| `default` | Chart defaults — quick tests, no overlay applied |
| `minimum` | Absolute floor — fits e2-standard-4; use for cost parking or CI smoke tests |
| `dev` | Single replica, minimal resources — dev/CI environments |
| `production` | Multi-replica with HPA — recommended for real workloads |
| `production-large` | High-memory / high-CPU — 50+ users or 1000+ traces/sec |

After changing `sizing_profile`, re-run `make init-values` to merge the sizing profile, then `make deploy`. With SmithDB enabled and `smithdb_sizing` unset, the profile also sets the SmithDB size, so run `make deploy-all` ([SMITHDB.md](SMITHDB.md#sizing)).

`make init-values` merges the example of the profile on every run, so a module upgrade that changes an example takes effect at the next `make init-values`. Put your own sizing changes in `helm/values/langsmith-values-local.yaml`, which merges after the profile and every feature.

> **Minimum profile + LGP?** Run `make patch-lgp` after deploy to right-size LangGraph Platform CRs. The operator overwrites Deployment patches, so the CRs must be targeted directly.

---

## Pass 1 — Terraform Infrastructure

```bash
# Authenticate
gcloud auth login
gcloud config set project <your-project-id>
gcloud auth application-default login

# Recommended workflow
cd modules/gcp
make preflight
make init
make plan
make apply

# Configure
cd modules/gcp/infra
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars with your values

# Direct Terraform (equivalent)
terraform init
terraform plan -var-file=terraform.tfvars
terraform apply -var-file=terraform.tfvars

# Get cluster credentials
make kubeconfig

# Verify
kubectl get nodes
kubectl get ns
kubectl get pods -n cert-manager
kubectl get pods -n keda
kubectl get secrets -n langsmith
```

---

## Pass 2 — LangSmith Helm Deploy

```bash
# Recommended: use the scripted deployment
cd modules/gcp
make init-values   # writes langsmith-values.yaml and langsmith-values-overrides.yaml
make deploy        # runs helm upgrade --install with the two files

# Check what was deployed
helm status langsmith -n langsmith
kubectl get pods -n langsmith

# Get Gateway IP for DNS
kubectl get gateway -n envoy-gateway-system \
  -o jsonpath='{.items[0].status.addresses[0].value}'
```

---

## Pass 3 — LangSmith Deployments

**Prerequisite:** Pass 2 healthy — all core pods Running/Completed.

Adds `host-backend`, `listener`, and `operator`. The operator spawns agent deployment pods on demand. Required before enabling Agent Builder or Insights.

**Step 1 — enable flag in `infra/terraform.tfvars`:**

```hcl
enable_deployments = true
```

**Step 2 — apply and deploy:**

```bash
make apply          # pushes enable_deployments flag
make init-values    # picks up enable_deployments = true
make deploy         # rolls out host-backend + listener + operator
```

**Verify:**

```bash
kubectl get pods -n langsmith | grep -E "host-backend|listener|operator"
# Expected: all Running

kubectl get lgp -n langsmith      # list LangSmith Deployments
kubectl get crd | grep langchain  # operator CRDs registered
kubectl get pods -n keda          # KEDA running
```

> **Watchout:** `config.deployment.url` must include `https://`. Missing the protocol → operator-spawned agents stuck in `DEPLOYING` indefinitely.

---

## Pass 4 — Fleet (v0.15+ Standalone Agent Builder)

**Prerequisite:** Pass 2 healthy. Does **not** require Pass 3 (LangSmith Deployments).

Fleet is the standalone replacement for the bundled Agent Builder (removed in chart v0.15). It runs as its own microservice with dedicated Cloud SQL and Memorystore provisioned by Terraform.

> **Chart v0.15+.** `config.agentBuilder.*` is deprecated — use the top-level `fleet.*` block via `enable_fleet` instead.

**Step 1 — enable flag in `infra/terraform.tfvars`:**

```hcl
enable_fleet = true   # replaces enable_agent_builder (deprecated in chart v0.15+)
```

**Step 2 — apply and deploy:**

```bash
make apply          # provisions fleet Cloud SQL DB + K8s secrets
make init-values    # merges the Fleet example; make deploy writes its encryption key into langsmith-config
make deploy         # rolls out fleet api-server, queue, tool-server, trigger-server
```

**Verify:**

```bash
kubectl get pods -n langsmith | grep -E "fleet|tool-server|trigger-server"
# Expected: fleet api-server, queue, tool-server, trigger-server Running
```

---

## Pass 5 — Standalone Polly + Insights (v0.15+)

**Prerequisite:** Pass 2 healthy. Does **not** require Pass 3 or Pass 4.

In chart 0.15+, Polly and Insights run as standalone microservices with dedicated Cloud SQL and Memorystore provisioned by Terraform. The bundled `config.polly.*` and `config.insights.*` paths were removed; the top-level `polly` and `insights` blocks are the only supported path.

> **Chart 0.16.** `config.polly.*` and `config.insights.*` are rejected — use the top-level `polly.*` and `insights.*` blocks via the standalone flags below instead.

**Step 1 — enable flags in `infra/terraform.tfvars`:**

```hcl
enable_standalone_polly    = true   # replaces enable_polly    (deprecated in chart v0.15+)
enable_standalone_insights = true   # replaces enable_insights (deprecated in chart v0.15+)
```

**Step 2 — apply and deploy:**

```bash
make apply          # provisions polly + insights Cloud SQL DBs + K8s secrets
make init-values    # merges the standalone Polly and Insights examples
make deploy
```

**Verify:**

```bash
kubectl get pods -n langsmith | grep -E "polly|insights"
# Expected: standalone-polly api-server + queue Running, standalone-insights api-server + queue Running
```

> **Encryption keys must never change after first enable.** `polly_encryption_key` and `insights_encryption_key` are write-once — rotating either permanently breaks existing encrypted data.

---

## Expected Pods by Pass

**Pass 2 — base:**

```
langsmith-ace-backend-xxx          1/1  Running    0
langsmith-backend-xxx              1/1  Running    0
langsmith-backend-auth-bootstrap   0/1  Completed  0
langsmith-backend-migrations       0/1  Completed  0
langsmith-clickhouse-0             1/1  Running    0
langsmith-frontend-xxx             1/1  Running    0
langsmith-ingest-queue-xxx         1/1  Running    0
langsmith-platform-backend-xxx     1/1  Running    0
langsmith-playground-xxx           1/1  Running    0
langsmith-queue-xxx                1/1  Running    0
```

**Pass 3 adds:**

```
langsmith-host-backend-xxx         1/1  Running    0
langsmith-listener-xxx             1/1  Running    0
langsmith-operator-xxx             1/1  Running    0
```

**Pass 4 adds (Fleet standalone, chart v0.15+):**

```
langsmith-fleet-api-server-xxx         1/1  Running    0
langsmith-fleet-queue-xxx              1/1  Running    0
langsmith-fleet-tool-server-xxx        1/1  Running    0
langsmith-fleet-trigger-server-xxx     1/1  Running    0
```

**Pass 5 adds (Standalone Polly + Insights, chart v0.15+):**

```
langsmith-standalone-polly-api-server-xxx      1/1  Running    0
langsmith-standalone-polly-queue-xxx           1/1  Running    0
langsmith-standalone-insights-api-server-xxx   1/1  Running    0
langsmith-standalone-insights-queue-xxx        1/1  Running    0
```

---

## Key Watchouts

> **Uninstall Helm BEFORE `terraform destroy`.** The Envoy Gateway load balancer references the VPC — leaving it blocks VNet deletion. Always run `make uninstall` first.

> **`config.deployment.url` must include `https://`.** Missing the protocol → operator-spawned agents stuck in `DEPLOYING` indefinitely.

> **`config.deployment.enabled: true` is required for Pass 3.** Setting only the URL without `enabled: true` causes the chart to silently skip `listener` and `operator`.

> **Encryption keys must never change after first enable.** `polly_encryption_key` and `insights_encryption_key` are write-once — rotating either permanently breaks existing encrypted data.

> **Chart 0.16 schema change.** `config.polly.*` and `config.insights.*` are rejected, and `config.agentBuilder.*` no longer deploys an agent runtime now that the bundled bootstrap Job is gone. Use the top-level `fleet.*`, `polly.*`, and `insights.*` standalone blocks instead — enabled via `enable_fleet`, `enable_standalone_polly`, and `enable_standalone_insights`.

> **Envoy Gateway IP changes on teardown.** GCP releases the external IP when the Gateway is deleted. After `terraform destroy` + re-apply, a new IP is issued — update your DNS A record.

> **langsmith-ksa annotation is not permanent.** The operator creates `langsmith-ksa` at runtime — it does not survive namespace deletion. `deploy.sh` re-annotates it idempotently; re-run `make deploy` if operator pods lose GCS access after a cluster rebuild.

---

## Common kubectl Commands

```bash
# All pods — status, restarts, age
kubectl get pods -n langsmith

# Watch pods in real time
kubectl get pods -n langsmith -w

# Describe a crashing/pending pod
kubectl describe pod <pod-name> -n langsmith

# Pod logs (live)
kubectl logs <pod-name> -n langsmith --tail=100 -f

# Previous crashed container logs
kubectl logs <pod-name> -n langsmith --previous --tail=50

# Stream backend logs
kubectl logs -n langsmith deploy/langsmith-backend --tail=100 -f

# Gateway / HTTPRoute
kubectl get gateway -n envoy-gateway-system
kubectl get httproute -n langsmith
kubectl get svc -n envoy-gateway-system

# TLS
kubectl get certificate -n langsmith
kubectl get challenges -n langsmith
kubectl describe certificate <cert-name> -n langsmith
kubectl get clusterissuer

# Workload Identity
kubectl get serviceaccount langsmith-ksa -n langsmith -o yaml | grep annotation -A5

# Helm status
helm status langsmith -n langsmith
helm history langsmith -n langsmith
helm get values langsmith -n langsmith

# LangSmith Deployments
kubectl get lgp -n langsmith
kubectl get crd | grep langchain
```

---

## Common gcloud Commands

```bash
# Re-auth if you hit oauth2 invalid_grant / invalid_rapt errors
gcloud auth login
gcloud auth application-default login

# Get cluster credentials
gcloud container clusters get-credentials <cluster-name> --region <region> --project <project-id>

# List clusters
gcloud container clusters list --project <project-id>

# Check cluster status
gcloud container clusters describe <cluster-name> --region <region> --format="value(status)"

# Check Cloud SQL
gcloud sql instances list --project <project-id>
gcloud sql instances describe <instance-name> --format="value(ipAddresses)"

# Check Memorystore Redis
gcloud redis instances list --region <region>
gcloud redis instances describe <instance-name> --region <region> --format="value(host)"

# Check GCS bucket
gsutil ls gs://<bucket-name>
gsutil iam get gs://<bucket-name>

# Check Workload Identity binding
gcloud iam service-accounts get-iam-policy <gsa-email> --project <project-id>

# Check enabled APIs
gcloud services list --enabled --project <project-id>

# Check VPC peering
gcloud services vpc-peerings list --network <vpc-name> --project <project-id>

# Check Secret Manager secrets
gcloud secrets list --project <project-id> --filter="name:langsmith"
gcloud secrets versions access latest --secret=<secret-id> --project <project-id>
```

---

## Terraform Commands

Every terraform target accepts `ARGS`, which is appended to the terraform command:

```bash
cd modules/gcp

make init    ARGS="-upgrade"                     # re-resolve provider versions
make plan    ARGS="-target=module.gke_cluster"   # plan one module
make plan    ARGS="-out=tfplan"                  # save a plan file
make apply   ARGS="tfplan"                       # apply that saved plan
make apply   ARGS="-auto-approve"                # skip the approval prompt
make destroy ARGS="-target=module.redis"         # destroy one module
```

For any other subcommand, `make tf` runs against `infra/`:

```bash
make tf ARGS="output"
make tf ARGS="output -raw cluster_name"
make tf ARGS="output -raw storage_bucket_name"
make tf ARGS="state list"
make tf ARGS="state list module.gke_cluster"   # filter state to one module
make tf ARGS="validate"
make tf ARGS="refresh"
```

`make tf ARGS="..."` is exactly `terraform -chdir=infra ...`, so you can also run terraform directly from `modules/gcp/infra` if you prefer.

---

## Teardown

```bash
# 1. Remove LangSmith Deployments (if Pass 3 was enabled)
kubectl delete lgp --all -n langsmith 2>/dev/null || true

# 2. Uninstall LangSmith
make uninstall    # or: helm/scripts/uninstall.sh

# 3. Set deletion protection = false in terraform.tfvars, then:
make destroy
```

> Set `gke_deletion_protection = false` and `postgres_deletion_protection = false` before running `make destroy` in production.
