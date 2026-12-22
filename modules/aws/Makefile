# LangSmith AWS Deployment — Task Runner
#
# First time?        make quickstart
# Pass 1 (infra):    make setup-env → make init → make plan → make apply
# Pass 2 (tls):      make tls   (BYO ACM cert + Route53 A alias — when langsmith_domain is set)
# Pass 2 (helm):     make init-values → make deploy
# Secrets:           make secrets   (check SSM status + TF_VAR_* export guidance)
# Fast deploy:       make quickdeploy   (chains apply → kubeconfig → init-values → deploy)
# Post-infra check:  make preflight-post
# Full deploy:       make deploy-all
# Teardown:          make uninstall → make destroy → make purge-secrets → make clean
# BYO SG teardown:   make teardown-byo-sg BYO_SECURITY_GROUP_IDS="sg-..." → make destroy
# Where am I?        make status
# Terraform flags:   make plan ARGS="-target=module.eks"   (see make help)

.PHONY: help quickstart test-quickstart status status-quick setup-env init plan apply destroy teardown-byo-sg purge-secrets tf \
        preflight preflight-post preflight-ssm kubeconfig ssm secrets secrets-list tls \
        init-values deploy apply-eso sso uninstall clean deploy-all \
        test-e2e test-values test-permutations test-parallel test-custom-ca \
        quickdeploy quickdeploy-auto

INFRA_DIR := infra
HELM_DIR  := helm

# Resolve once per Make invocation, not when setup-env.sh is sourced. An
# explicit TF_VAR_branch or a branch in tfvars takes precedence.
ifndef TF_VAR_branch
export TF_VAR_branch := $(shell bash $(INFRA_DIR)/scripts/branch-tag.sh)
endif

help: ## Show available targets
	@echo ""
	@echo "  \033[1mUsage:\033[0m make <target> [ARGS=\"<extra flags>\"]"
	@echo ""
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2}'
	@echo ""
	@echo "  \033[1mARGS is appended to the terraform command:\033[0m"
	@echo "    make init    ARGS=\"-upgrade\"                 # re-resolve provider versions"
	@echo "    make plan    ARGS=\"-target=module.eks\"       # plan one module"
	@echo "    make plan    ARGS=\"-out=tfplan\"              # save a plan file"
	@echo "    make apply   ARGS=\"tfplan\"                   # apply that saved plan"
	@echo "    make apply   ARGS=\"-auto-approve\"            # skip the approval prompt"
	@echo "    make destroy ARGS=\"-target=module.redis\"     # destroy one module"
	@echo "    make teardown-byo-sg BYO_SECURITY_GROUP_IDS=\"sg-... sg-...\"  # delete supplied SGs after destroy"
	@echo ""
	@echo "  \033[1mAny other terraform command — no need to remember -chdir:\033[0m"
	@echo "    make tf      ARGS=\"output\"                   # all infra outputs"
	@echo "    make tf      ARGS=\"output -raw cluster_name\""
	@echo "    make tf      ARGS=\"state list\"               # inspect infra state"
	@echo ""
	@echo "  \033[1mThe test targets take ARGS too, as a test subset — not terraform flags:\033[0m"
	@echo "    make test-permutations ARGS=\"1 2 5\"          # run permutations 1, 2 and 5"
	@echo ""

status: ## Check deployment state and show what to run next
	$(INFRA_DIR)/scripts/status.sh

status-quick: ## Quick status check (skip SSM and K8s queries)
	$(INFRA_DIR)/scripts/status.sh --quick

quickstart: ## Interactive setup wizard — generates terraform.tfvars
	$(INFRA_DIR)/scripts/quickstart.sh

test-quickstart: ## Test AWS QuickStart and its generated configuration (no AWS calls)
	$(INFRA_DIR)/scripts/test-quickstart.sh

test-custom-ca: ## Unit-test the custom CA values block and the deploy.sh Secret check (no AWS calls)
	$(INFRA_DIR)/scripts/test-custom-ca.sh

# ── Pass 1: Infrastructure ────────────────────────────────────────────────────

setup-env: ## Set up secrets in SSM (prints the source command you need to run)
	@echo ""
	@if [ -n "$$TF_VAR_langsmith_api_key_salt" ]; then \
		echo "  \033[32m✔\033[0m  Environment already configured (TF_VAR_* vars are set)."; \
		echo "     To re-run: unset TF_VAR_langsmith_api_key_salt && source $(INFRA_DIR)/scripts/setup-env.sh"; \
	else \
		echo "  \033[1msetup-env.sh must be sourced so it can export variables into your shell.\033[0m"; \
		echo "  Make runs commands in a subshell, so it cannot do this for you."; \
		echo ""; \
		echo "  Copy and run:"; \
		echo ""; \
		echo "    \033[36msource $(INFRA_DIR)/scripts/setup-env.sh\033[0m"; \
	fi
	@echo ""

init: ## terraform init (infra); keeps state in S3 when infra/backend.hcl exists
	$(INFRA_DIR)/scripts/tf-init.sh $(ARGS)

plan: ## terraform plan (infra)
	bash $(INFRA_DIR)/scripts/backend-check.sh
	terraform -chdir=$(INFRA_DIR) plan $(ARGS)

apply: ## terraform apply (infra)
	bash $(INFRA_DIR)/scripts/backend-check.sh
	bash $(INFRA_DIR)/scripts/upgrade-guard.sh
	terraform -chdir=$(INFRA_DIR) apply $(ARGS)

destroy: ## terraform destroy (infra) — run make uninstall first
	bash $(INFRA_DIR)/scripts/backend-check.sh
	terraform -chdir=$(INFRA_DIR) destroy $(ARGS)
	@echo ""
	@echo "  ✔ Infrastructure destroyed."
	@echo ""
	@echo "  Next step: delete this deployment's SSM secrets."
	@echo "    make purge-secrets"
	@echo ""

teardown-byo-sg: ## Delete supplied SGs from a Terraform-created VPC after make destroy
	BYO_SECURITY_GROUP_IDS="$(BYO_SECURITY_GROUP_IDS)" $(INFRA_DIR)/scripts/teardown-byo-sg.sh

tf: ## Any terraform command in infra/ (make tf ARGS="state list")
	terraform -chdir=$(INFRA_DIR) $(ARGS)

purge-secrets: ## Delete SSM secrets after Terraform has no managed resources
	$(INFRA_DIR)/scripts/purge-secrets.sh

preflight: ## Run infra preflight checks (ARGS="--domain <d>" / "--create-test-resources")
	$(INFRA_DIR)/scripts/preflight.sh $(ARGS)

preflight-post: kubeconfig ## Post-infra preflight: kubectl + SSM params + helm values
	$(INFRA_DIR)/scripts/preflight.sh --post-infra

preflight-ssm: ## Check SSM params are populated (run after make setup-env)
	$(INFRA_DIR)/scripts/preflight.sh --ssm-only

kubeconfig: ## Update kubeconfig for the EKS cluster (must be sourced — prints the command)
	@echo ""
	@if [ -n "$$KUBECONFIG" ] && echo "$$KUBECONFIG" | grep -q "langsmith"; then \
		echo "  \033[32m✔\033[0m  KUBECONFIG already set: $$KUBECONFIG"; \
		echo "     To re-run: unset KUBECONFIG && source $(INFRA_DIR)/scripts/set-kubeconfig.sh"; \
	else \
		echo "  \033[1mset-kubeconfig.sh must be sourced so it can export KUBECONFIG into your shell.\033[0m"; \
		echo "  Make runs commands in a subshell, so it cannot do this for you."; \
		echo ""; \
		echo "  Copy and run:"; \
		echo ""; \
		echo "    \033[36msource $(INFRA_DIR)/scripts/set-kubeconfig.sh\033[0m"; \
	fi
	@echo ""

ssm: ## Interactive SSM parameter manager (or: ./infra/scripts/manage-ssm.sh <cmd>)
	$(INFRA_DIR)/scripts/manage-ssm.sh

secrets: ## Show SSM secrets status and export guidance (source setup-env.sh to populate)
	$(INFRA_DIR)/scripts/secrets-status.sh

secrets-list: ## List all SSM parameters for this deployment
	$(INFRA_DIR)/scripts/manage-ssm.sh list

tls: ## BYO ACM cert + Route53 A alias (requires langsmith_domain in tfvars, run after make apply)
	$(HELM_DIR)/scripts/tls.sh

# ── Pass 2: Helm Deployment (scripts) ────────────────────────────────────────

init-values: kubeconfig ## Generate Helm values from Terraform outputs
	$(HELM_DIR)/scripts/init-values.sh

deploy: ## Deploy LangSmith via Helm
	$(HELM_DIR)/scripts/deploy.sh

apply-eso: ## Re-apply ESO ClusterSecretStore + ExternalSecret (no Helm redeploy)
	$(HELM_DIR)/scripts/apply-eso.sh

sso: ## Turn on SSO (OIDC) login after a working password install — one-way
	$(HELM_DIR)/scripts/sso.sh

uninstall: ## Uninstall LangSmith Helm release (the sandbox runtime first with an external runtime)
	$(HELM_DIR)/scripts/uninstall.sh

clean: ## Remove local generated files (run after make destroy and make purge-secrets)
	$(INFRA_DIR)/scripts/clean.sh

test-e2e: ## Run E2E gateway tests (ALB or Envoy Gateway)
	$(HELM_DIR)/scripts/test-e2e.sh

test-values: ## Render the Helm values and check sizing, autoscaling and chart-default requests (needs helm)
	$(HELM_DIR)/scripts/test-values.sh

test-permutations: ## Run permutation tests sequentially on current cluster (ARGS="1 2 5" for subset)
	$(INFRA_DIR)/scripts/test-permutations.sh $(ARGS)

test-parallel: ## Run permutation tests in parallel across isolated clusters — your cluster untouched
	$(INFRA_DIR)/scripts/test-orchestrator.sh $(ARGS)

# ── Combo Targets ─────────────────────────────────────────────────────────────

deploy-all: apply kubeconfig init-values deploy ## Full deploy: infra apply → kubeconfig → init-values → helm deploy

quickdeploy: ## Full deploy in one command (must have run: source setup-env.sh + make quickstart)
	$(INFRA_DIR)/scripts/quickdeploy.sh

quickdeploy-auto: ## Full deploy non-interactive (auto-approve terraform)
	$(INFRA_DIR)/scripts/quickdeploy.sh --yes
