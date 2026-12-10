---
title: "Troubleshooting Guide"
description: "Symptom -> root cause -> fix index for this module's real, built LangSmith-on-OCP deployment."
provider: "ocp"
type: "troubleshooting"
---

# LangSmith on OCP — Troubleshooting Guide

This is an index, not the primary source — most of this module's actual troubleshooting
content lives in two more detailed places, kept there so it isn't duplicated and drift
out of sync:

- **`SCC_PATTERNS.md`** — every `SecurityContextConstraints`/admission rejection this
  module has hit (Postgres, Redis, ClickHouse, RustFS, sandbox-host, SmithDB, the
  standalone agent-store pairs, local-path-provisioner), each with the exact symptom,
  root cause, and copy-pasteable Terraform + `values-v18.yaml` fix.
- **`E2E_WALKTHROUGH.md`**'s "Known gotchas" table and **`LANGSMITH_INSTALL.md`** §5 —
  everything else: install-time/PVC/probe/provider-pin issues, with root cause and fix.

Use this page to figure out *which* of those two to check.

---

## Quick triage

| Symptom | Likely cause | Where to look |
|---|---|---|
| Pod stuck `Pending`, PVC stuck `Pending` | local-path-provisioner SCC/SELinux issue, or genuine CPU/memory capacity shortfall | `SCC_PATTERNS.md` first; if the pod's own `oc describe` says `Insufficient cpu`/`Insufficient memory` instead of an SCC/admission error, it's capacity — see `ARCHITECTURE.md`'s CPU-request-audit section and the SmithDB sizing note |
| Pod rejected at admission (`unable to validate against any security context constraint`, `fsGroup`/`runAsUser` errors) | SCC binding missing or pod spec doesn't request privileged | `SCC_PATTERNS.md` — find the component, apply the matching Terraform + values snippet |
| Pod crash-looping on a startup/liveness/readiness probe timeout, but not a scheduling/admission error | Real CPU starvation under node-wide contention, not OOMKilled (check `exitCode`/`reason` in `oc describe pod`'s last-state — `0`/`"Completed"` means a graceful kubelet-triggered restart, not a crash) — confirmed pattern this session on `langsmith-queue`/`langsmith-listener` (exec-based liveness probes timing out under CPU throttling) and earlier on Fleet's apiServer/queue (CPU-request-defaulted-to-limit) | `oc adm top pod`/`oc adm top node` to confirm real usage vs. requests/limits, then set **explicit `requests.cpu`** sized toward real usage (not just `limits.cpu` — an unset request gets starved of CFS share under contention even with headroom in the limit) plus a more generous probe `timeoutSeconds`/`failureThreshold`. See `ARCHITECTURE.md`'s SmithDB section for the full `queue`/`listener` diagnosis — note the fix there was substantially mitigating, not a full resolution; genuine node-capacity limits don't go away with a values-file tweak alone |
| `helm upgrade` fails outright, or converges but several unrelated Deployments roll simultaneously | likely an unpinned `~`/`^` chart version silently resolving to a newer patch than intended | `CLAUDE.md`'s "Chart versioning" section — always pin the exact patch |
| `terraform apply` fails with mixed-address-family NSG error | Azure rejects a `security_rule` mixing IPv4/IPv6 | split into separate rules (`azure-host/main.tf`) |
| Cluster install stalls at `Waiting for bootkube`/`controller` | missing/misconfigured API VIP | `CLAUDE.md`'s VIP design-decision note, `SESSION_LOG.md` §8 |
| `kubernetes_stateful_set_v1` throws "Unexpected Identity Change" | provider pinned to an exact version (`2.38.0`) deliberately — don't loosen the pin as a shortcut | `E2E_WALKTHROUGH.md`'s gotchas table |

---

## Reference

- [LangSmith Self-Hosted Changelog](https://docs.langchain.com/langsmith/self-hosted-changelog)
- [OpenShift SCC Documentation](https://docs.openshift.com/container-platform/latest/authentication/managing-security-context-constraints.html)
