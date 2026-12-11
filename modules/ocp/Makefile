# LangSmith on OCP (3-node compact cluster on one Azure VM) — Task Runner
#
# Where am I?         make status
# Inputs:             make setup-env → make preflight
# Apply 1 (cluster):  make init → make apply-cluster        (30-60+ min)
# Apply 2 (bootstrap):make apply
# Let's Encrypt:      make cluster-issuer                   (manual step, after Apply 2)
# Apply 3:            make apply                            (no-op for datastores; keeps the sequence)
# LangSmith:          make deploy → make test-e2e           (installs KEDA first if missing)
# Optional:           make observability                    (UWM, ServiceMonitors, Grafana, bundle)
# Everything:         make deploy-all                       (all of the above, in order, minus observability)
# Teardown:           make uninstall → make destroy → make clean
# Terraform flags:    make apply ARGS="-auto-approve"   ·   make tf ARGS="state list"
#
# The three applies can't be collapsed into one — see CLAUDE.md, "The three-apply sequence".

.PHONY: help status status-quick setup-env preflight init plan plan-cluster apply-cluster \
        apply tf cluster-issuer kubeconfig keda deploy observability test-e2e uninstall \
        destroy clean deploy-all quickdeploy

INFRA_DIR := infra
HELM_DIR  := helm
ARGS      ?=

# Same file the scripts use (infra/scripts/_common.sh): Apply 1's output, not your
# shell's KUBECONFIG. Override deliberately with OCP_KUBECONFIG=/path.
KUBECONFIG_FILE := $(or $(OCP_KUBECONFIG),$(CURDIR)/generated/kubeconfig)

help: ## Show available targets
	@echo ""
	@echo "  \033[1mUsage:\033[0m make <target> [ARGS=\"<extra terraform flags>\"]"
	@echo ""
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'
	@echo ""
	@echo "  \033[1mOrder for a fresh build:\033[0m"
	@echo "    setup-env → preflight → init → apply-cluster → apply → cluster-issuer → apply → deploy → test-e2e"
	@echo ""
	@echo "  \033[1mARGS is appended to the terraform command:\033[0m"
	@echo "    make init    ARGS=\"-upgrade\"                  # re-resolve provider versions"
	@echo "    make apply   ARGS=\"-auto-approve\"             # no approval prompt"
	@echo "    make tf      ARGS=\"state list\"                # any other terraform command"
	@echo ""
	@echo "  \033[1mEnv knobs:\033[0m CHART_VERSION (exact, default 0.18.23) · KEDA_VERSION · GRAFANA_HOST ·"
	@echo "    GRAFANA_CHART_VERSION · HELM_REF · LANGSMITH_API_KEY (test-e2e ingest) · WAIT_SECONDS ·"
	@echo "    OCP_KUBECONFIG · ASSUME_YES=1 (skip confirmations)"
	@echo ""

status: ## Check deployment state and show what to run next
	$(INFRA_DIR)/scripts/status.sh

status-quick: ## Status without cluster queries
	$(INFRA_DIR)/scripts/status.sh --quick

# ── Inputs ───────────────────────────────────────────────────────────────────

setup-env: ## Check terraform.auto.tfvars; fill missing secrets in infra/secrets.auto.tfvars (chmod 600)
	$(INFRA_DIR)/scripts/setup-env.sh

preflight: ## Local checks (SSH key, pull secret, tools, az login); cluster checks once it exists
	$(INFRA_DIR)/scripts/preflight.sh

# ── Terraform ────────────────────────────────────────────────────────────────

init: ## terraform init (infra)
	terraform -chdir=$(INFRA_DIR) init $(ARGS)

plan-cluster: ## terraform plan for Apply 1 only (host + cluster)
	$(INFRA_DIR)/scripts/terraform.sh plan -target=module.azure_host -target=module.k8s_cluster $(ARGS)

apply-cluster: ## Apply 1: -target=module.azure_host -target=module.k8s_cluster (SSH-drives 00-05-*.sh)
	$(INFRA_DIR)/scripts/terraform.sh apply -target=module.azure_host -target=module.k8s_cluster $(ARGS)

plan: ## terraform plan (full; needs Apply 1's kubeconfig)
	$(INFRA_DIR)/scripts/terraform.sh plan $(ARGS)

apply: ## Apply 2 / Apply 3: full terraform apply (refuses to run before Apply 1)
	$(INFRA_DIR)/scripts/terraform.sh apply $(ARGS)

tf: ## Any terraform command in infra/ (make tf ARGS="state list")
	$(INFRA_DIR)/scripts/terraform.sh $(ARGS)

# ── Cluster ──────────────────────────────────────────────────────────────────

cluster-issuer: ## Apply the letsencrypt-prod ClusterIssuer (email from letsencrypt_email in tfvars)
	KUBECONFIG="$(KUBECONFIG_FILE)" $(HELM_DIR)/scripts/apply-cluster-issuer.sh

kubeconfig: ## Print the export line for this cluster's kubeconfig (make can't set your shell's env)
	@echo ""
	@if [ -f "$(KUBECONFIG_FILE)" ]; then \
		echo "  Copy and run:"; \
		echo ""; \
		echo "    \033[36mexport KUBECONFIG=$(KUBECONFIG_FILE)\033[0m"; \
		echo ""; \
		echo "  kubeadmin console password: $(CURDIR)/generated/kubeadmin-password (do not paste it anywhere)"; \
	else \
		echo "  \033[31m✘\033[0m  $(KUBECONFIG_FILE) not found — run make apply-cluster (Apply 1) first."; \
	fi
	@echo ""

# ── LangSmith ────────────────────────────────────────────────────────────────

keda: ## Install/upgrade KEDA 2.20.1 (the chart's ScaledObjects need its CRDs)
	$(HELM_DIR)/scripts/install-keda.sh

deploy: ## helm upgrade --install LangSmith 0.18.23 (values.yaml + values-v18 + tfvars host + secrets overlay)
	$(HELM_DIR)/scripts/deploy.sh

observability: ## User-workload monitoring, ServiceMonitors, Grafana + Route, observability bundle
	$(HELM_DIR)/scripts/observability.sh

test-e2e: ## Smoke test: pods Ready, PVCs Bound, Route HTTPS 200 + valid cert, API, optional ingest
	$(HELM_DIR)/scripts/test-e2e.sh

# ── Teardown ─────────────────────────────────────────────────────────────────

uninstall: ## TEARDOWN.md steps 1-4: lgp CRs/CRD, Helm releases, add-ons, cert-manager, namespace
	$(HELM_DIR)/scripts/uninstall.sh

destroy: ## terraform destroy (infra) — run make uninstall first
	$(INFRA_DIR)/scripts/terraform.sh destroy $(ARGS)

clean: ## Remove generated kubeconfig/kubeadmin-password/overlays (after destroy; asks first)
	$(INFRA_DIR)/scripts/clean.sh

# ── Combo ────────────────────────────────────────────────────────────────────
# Sub-makes, not prerequisites: Apply 2 and Apply 3 are the same `apply` target and
# make runs a prerequisite only once per invocation.

deploy-all: ## Full build: setup-env → preflight → init → Apply 1 → Apply 2 → cluster-issuer → Apply 3 → deploy → test-e2e
	$(MAKE) setup-env
	$(MAKE) preflight
	$(MAKE) init ARGS=
	$(MAKE) apply-cluster ARGS="$(ARGS)"
	$(MAKE) apply ARGS="$(ARGS)"
	$(MAKE) cluster-issuer
	$(MAKE) apply ARGS="$(ARGS)"
	$(MAKE) deploy
	WAIT_SECONDS=$${WAIT_SECONDS:-600} $(MAKE) test-e2e

quickdeploy: ## deploy-all without approval prompts (ARGS=-auto-approve, ASSUME_YES=1)
	ASSUME_YES=1 $(MAKE) deploy-all ARGS="-auto-approve $(ARGS)"
