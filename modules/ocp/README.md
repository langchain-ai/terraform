# LangSmith on OCP

Terraform + shell tooling that builds a 3-node compact OpenShift cluster (nested
virtualization on a single Azure VM) and deploys a self-hosted LangSmith instance onto
it — chart 0.18.23, Tier 1 (chart-bundled Postgres/Redis/RustFS), ClickHouse replaced
by SmithDB, Fleet (LangGraph Platform Deployments) and Sandboxes enabled. Built and
verified as a POC/lab cluster, not a production reference architecture.

This file is a landing page — the real content lives in dedicated docs:

## Before you start

You'll need, at minimum: an Azure subscription with real VM quota and a DNS zone you
control, a **Red Hat pull secret** (free — [console.redhat.com/openshift/install/pull-secret](https://console.redhat.com/openshift/install/pull-secret),
hard-checked by `infra/scripts/local-preflight.sh`), an **SSH keypair** for the
install VM, and a **LangSmith license key** for the Helm install itself. See
`E2E_WALKTHROUGH.md`'s Prerequisites section for the complete list and detail.

## Quick start (make)

Run from this directory. `make help` lists every target; `make status` tells you
where a build stands and what to run next.

```bash
make setup-env        # check infra/terraform.auto.tfvars, fill infra/secrets.auto.tfvars (mode 600)
make preflight        # SSH key, pull secret, tools, az login
make init
make apply-cluster    # Apply 1: Azure host + 3-node OCP cluster (30-60+ min)
make apply            # Apply 2: namespaces, SCC, cert-manager, Helm secrets overlay
make cluster-issuer   # Let's Encrypt ClusterIssuer (email from letsencrypt_email)
make apply            # Apply 3: no-op for datastores, kept for the sequence
make deploy           # KEDA if missing, then LangSmith 0.18.23
make test-e2e         # pods Ready, PVCs Bound, Route HTTPS 200 with a valid cert
make observability    # optional: user-workload monitoring, Grafana, alert rules
```

`make deploy-all` runs the whole sequence above (without `observability`) in order;
`make quickdeploy` does the same without approval prompts. Teardown is
`make uninstall` → `make destroy` → `make clean`. The raw Terraform/Helm commands each
target runs are in `E2E_WALKTHROUGH.md` and `QUICK_REFERENCE.md`.

| I want to... | Read |
|---|---|
| Understand the design and why things are built this way | [`CLAUDE.md`](./CLAUDE.md), [`ARCHITECTURE.md`](./ARCHITECTURE.md) |
| Build this from scratch | [`E2E_WALKTHROUGH.md`](./E2E_WALKTHROUGH.md) |
| Install onto an OCP cluster I already have | [`EXISTING_CLUSTER_INSTALL.md`](./EXISTING_CLUSTER_INSTALL.md) |
| Install or upgrade the LangSmith Helm release specifically | [`LANGSMITH_INSTALL.md`](./LANGSMITH_INSTALL.md) |
| Run a quick command without reading a full guide | [`QUICK_REFERENCE.md`](./QUICK_REFERENCE.md) |
| Fix something that's broken | [`TROUBLESHOOTING.md`](./TROUBLESHOOTING.md), [`SCC_PATTERNS.md`](./SCC_PATTERNS.md) |
| Tear the cluster down | [`TEARDOWN.md`](./TEARDOWN.md) |
| Set up the optional LLM auth proxy | [`LLM_AUTH_PROXY_SETUP.md`](./LLM_AUTH_PROXY_SETUP.md) |
| Set up cluster monitoring/observability | [`OBSERVABILITY_SETUP.md`](./OBSERVABILITY_SETUP.md) |

## Status

Built, deployed, and live-verified — not "Coming Soon." SmithDB was briefly stuck
`Pending` on a hard memory ceiling (16Gi per pod, the chart's smallest tier, didn't
reliably fit live headroom on any single node); it has since scheduled on its own as
memory freed up elsewhere, confirmed `Running` on master-1, 0 restarts, 60+ min
stable as of 2026-12-10. See `ARCHITECTURE.md`'s SmithDB section for the real numbers
and status.

## Reference

- [LangSmith Self-Hosted Docs](https://docs.langchain.com/langsmith/self_hosting)
- [LangSmith Self-Hosted Changelog](https://docs.langchain.com/langsmith/self-hosted-changelog)
- [OpenShift Documentation](https://docs.openshift.com)
