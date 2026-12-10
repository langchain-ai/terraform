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

## Auth

```bash
export KUBECONFIG=./generated/kubeconfig   # from infra/, after Apply 1
oc whoami
oc get nodes                                # should show 3 Ready nodes
```

---

## Build from scratch

```bash
cd infra
terraform init
terraform apply -target=module.azure_host -target=module.k8s_cluster   # Apply 1
terraform apply                                                         # Apply 2
KUBECONFIG=./generated/kubeconfig LETSENCRYPT_EMAIL=you@example.com \
  ../helm/scripts/apply-cluster-issuer.sh                                # manual
terraform apply                                                         # Apply 3 (no-op for datastores, see CLAUDE.md)
```

See `E2E_WALKTHROUGH.md` for what each step does and known gotchas.

## Install / upgrade LangSmith

```bash
cd helm/values
export KUBECONFIG=../../generated/kubeconfig
helm upgrade --install langsmith langchain/langsmith \
  --namespace langsmith \
  --version 0.18.23 \
  -f values.yaml -f values-v18.yaml -f langsmith-secrets.auto.yaml \
  --wait --timeout 15m
```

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
