---
title: "Quick Reference"
description: "Essential commands for managing this module's LangSmith-on-OCP deployment — real commands, not planned ones."
provider: "ocp"
type: "reference"
---

# LangSmith on OCP — Quick Reference

Real commands for the module as it exists today (3-node compact OCP cluster, chart
0.18.23, Tier 1 bundled datastores + SmithDB/Fleet). For the full build sequence see
`E2E_WALKTHROUGH.md`; for install-specific detail see `LANGSMITH_INSTALL.md`.

---

## Make targets (primary path)

Run from the module root. `make help` lists everything; `make status` shows what's
deployed and what to run next.

| Target | What it does |
|---|---|
| `make status` / `status-quick` | State of tfvars, secrets (presence only), Terraform state, cluster, release; next step |
| `make setup-env` | Checks `infra/terraform.auto.tfvars`; fills missing keys in `infra/secrets.auto.tfvars` (mode 600) — generates salts/Fernet keys/JWKs, prompts for license key + admin password, never prints values |
| `make preflight` | `infra/scripts/local-preflight.sh` + tools + `az login`; `helm/scripts/preflight-check.sh` once a kubeconfig exists |
| `make init` / `plan-cluster` / `plan` | `terraform init` / plan Apply 1 only / full plan |
| `make apply-cluster` | Apply 1 |
| `make apply` | Apply 2 and Apply 3 (refuses to run before Apply 1 has written the kubeconfig) |
| `make cluster-issuer` | `helm/scripts/apply-cluster-issuer.sh`, email from `letsencrypt_email` |
| `make kubeconfig` | Prints `export KUBECONFIG=<module>/generated/kubeconfig` |
| `make keda` | KEDA `2.20.1` (`make deploy` runs it when the CRDs are missing) |
| `make deploy` | LangSmith `0.18.23` via `helm/scripts/deploy.sh` |
| `make observability` | OBSERVABILITY_SETUP.md §2, §3, §6, §7 |
| `make test-e2e` | Pods Ready, PVCs Bound, RustFS Job, cert, Route HTTPS 200, API; ingest with `LANGSMITH_API_KEY` |
| `make uninstall` / `destroy` / `clean` | TEARDOWN.md steps 1-4 / `terraform destroy` / remove generated files |
| `make deploy-all` / `quickdeploy` | Full build in order / same without prompts |
| `make tf ARGS="..."` | Any terraform command in `infra/` |

`ARGS` is appended to terraform commands (`make apply ARGS="-auto-approve"`).
`CHART_VERSION` overrides the chart patch for `make deploy` and must be exact.

---

## Auth

```bash
export KUBECONFIG="$PWD/generated/kubeconfig"   # from the module root, after Apply 1 (make kubeconfig)
oc whoami
oc get nodes                                     # should show 3 Ready nodes
```

---

## Build from scratch — what the make targets run

```bash
cd infra
terraform init                                                          # make init
terraform apply -target=module.azure_host -target=module.k8s_cluster   # make apply-cluster (Apply 1)
terraform apply                                                         # make apply (Apply 2)
KUBECONFIG=../generated/kubeconfig LETSENCRYPT_EMAIL=you@example.com \
  ../helm/scripts/apply-cluster-issuer.sh                                # make cluster-issuer
terraform apply                                                         # make apply (Apply 3, no-op for datastores, see CLAUDE.md)
```

See `E2E_WALKTHROUGH.md` for what each step does and known gotchas.

## Install / upgrade LangSmith — what `make deploy` runs

```bash
export KUBECONFIG="$PWD/generated/kubeconfig"   # from the module root
helm upgrade --install keda kedacore/keda -n keda --create-namespace \
  --version 2.20.1 --wait --timeout 10m        # only if scaledobjects.keda.sh is missing
cd helm/values
helm upgrade --install langsmith langchain/langsmith \
  --namespace langsmith --create-namespace \
  --version 0.18.23 \
  -f values.yaml -f values-v18.yaml \
  -f langsmith-cluster.auto.yaml \
  -f langsmith-secrets.auto.yaml \
  --wait --timeout 15m
```

`langsmith-cluster.auto.yaml` (gitignored) is written by `deploy.sh` from
`hostname` in `infra/terraform.auto.tfvars`: `config.hostname` plus the ingress TLS
host. Running Helm by hand, leave it out if `values-v18.yaml` already has your host.

Always pin the exact patch (`0.18.23`), never a `~`/`^` range — see `CLAUDE.md`'s
"Chart versioning" section for why.

## Common checks

```bash
oc get pods -n langsmith                 # everything Running/Ready
oc get pvc -n langsmith                  # everything Bound, not Pending
oc get route -n langsmith                # the chart's own Route
oc adm top pods -n langsmith             # real CPU/mem vs. requests
oc get route langsmith -n langsmith -o jsonpath='{.spec.host}'
```

---

## Reference

- `E2E_WALKTHROUGH.md` — full build sequence and known gotchas
- `LANGSMITH_INSTALL.md` — install specifics, known issues, chart-upgrade history
- `SCC_PATTERNS.md` — every SecurityContextConstraints fix this module needed
- `TROUBLESHOOTING.md` — symptom → root cause → fix index
- `TEARDOWN.md` — safe destroy order
- [LangSmith Self-Hosted Docs](https://docs.langchain.com/langsmith/self_hosting)
- [LangSmith Self-Hosted Changelog](https://docs.langchain.com/langsmith/self-hosted-changelog)
