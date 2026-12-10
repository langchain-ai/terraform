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

| I want to... | Read |
|---|---|
| Understand the design and why things are built this way | [`CLAUDE.md`](./CLAUDE.md), [`ARCHITECTURE.md`](./ARCHITECTURE.md) |
| Build this from scratch | [`E2E_WALKTHROUGH.md`](./E2E_WALKTHROUGH.md) |
| Install or upgrade the LangSmith Helm release specifically | [`LANGSMITH_INSTALL.md`](./LANGSMITH_INSTALL.md) |
| Run a quick command without reading a full guide | [`QUICK_REFERENCE.md`](./QUICK_REFERENCE.md) |
| Fix something that's broken | [`TROUBLESHOOTING.md`](./TROUBLESHOOTING.md), [`SCC_PATTERNS.md`](./SCC_PATTERNS.md) |
| Tear the cluster down | [`TEARDOWN.md`](./TEARDOWN.md) |
| Set up the optional LLM auth proxy | [`LLM_AUTH_PROXY_SETUP.md`](./LLM_AUTH_PROXY_SETUP.md) |
| Set up cluster monitoring/observability | [`OBSERVABILITY_SETUP.md`](./OBSERVABILITY_SETUP.md) |
| See exactly what was built/hit/fixed, chronologically | [`SESSION_LOG.md`](./SESSION_LOG.md) |

## Status

Built, deployed, and live-verified — not "Coming Soon." Current known-open item:
SmithDB's memory footprint (16Gi per pod, the chart's smallest tier) doesn't reliably
fit this cluster's live memory headroom; it's deferred to the next full
teardown+rebuild rather than squeezed out of the current cluster. See
`ARCHITECTURE.md`'s SmithDB section for the real numbers and status.

## Reference

- [LangSmith Self-Hosted Docs](https://docs.langchain.com/langsmith/self_hosting)
- [LangSmith Self-Hosted Changelog](https://docs.langchain.com/langsmith/self-hosted-changelog)
- [OpenShift Documentation](https://docs.openshift.com)
