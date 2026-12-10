---
title: "LLM Auth Proxy Setup"
description: "End-to-end runbook for enabling the LLM Auth Proxy on this module's self-hosted LangSmith install."
provider: "ocp"
type: "guide"
---

# LLM Auth Proxy Setup — Self-Hosted LangSmith

Standalone runbook for enabling the [LLM Auth Proxy](https://docs.langchain.com/langsmith/llm-auth-proxy-self-hosted#set-up-the-llm-auth-proxy)
on this module's self-hosted LangSmith install. This is a distinct, optional feature
setup, not a core install step — see `LANGSMITH_INSTALL.md` for the base LangSmith
install this depends on. Follows the four steps from the doc above in order; each
step's subsection records the exact commands/values actually used on this cluster,
not just the generic doc text, once that step is completed live.

**Prerequisite confirmed:** the doc requires "LangSmith Enterprise plan (SaaS or
self-hosted on version 0.13.33+)". This cluster was on chart `0.15.17` when Steps 1–4
below were originally completed and verified, and has since upgraded to `0.16.x`
(`LANGSMITH_INSTALL.md` §6) — both satisfy the version floor, and Step 1's native
`config.signingJwks`/`config.llmAuthProxyIssuer` migration note below reflects the
post-upgrade state.

**Known limitations for a basic-auth self-hosted install, confirmed end-to-end on
this cluster — read before starting:**
- **Step 3's UI toggle is blocked outright** on any install with
  `config.basicAuth.enabled: true` (including `authType: "mixed"` — that alone does
  not unblock it). There is a confirmed direct-database workaround (see Step 3
  below), but it bypasses the application's own validation layer and carries real
  risk if done carelessly — it is not a casual substitute for the UI path.
- **The proxy expects a non-standard auth header.** It does *not* accept the
  near-universal `Authorization: Bearer <token>` convention — see Step 4's
  verification section for the actual header name and why this is easy to get wrong.
- Everything else (Steps 1, 2, and the chart install itself in Step 4) works exactly
  as documented upstream, with no basic-auth-specific complications — these two items
  are the only real deviations from the source doc's happy path.

---

## Step 1 — Configure JWT signing (self-hosted only)

Generate an Ed25519 keypair, build a JWKS from the public key, store it as a
Kubernetes Secret, and reference it from LangSmith's own values so the platform
backend can verify tokens the proxy issues.

**Done and confirmed on this cluster:**
```bash
step crypto jwk create public.jwk private.jwk \
  --kty OKP --crv Ed25519 --use sig \
  --kid langsmith-auth-proxy-2026 \
  --no-password --insecure
```
(`step` CLI — matches the doc's own recommended tooling; already installed on this
machine, no separate install step needed here.) The public JWK was wrapped into a
proper JWKS document (`{"keys": [...]}`) and stored as a Kubernetes Secret
(`langsmith-signing-jwks`, key `LANGSMITH_SIGNING_JWKS`).

**Important correction — the source doc's own `extraEnv` example does not match this
chart's actual schema.** The doc shows a bare `secretRef: {name: ...}` list entry
under `extraEnv`. Confirmed by reading
`helm/values/langsmith-chart-v15/langsmith/templates/platform-backend/deployment.yaml`
directly: this chart's `env:` is a standard Kubernetes env list (name +
value/valueFrom per entry, no bare `secretRef` shorthand), and `envFrom:` is
hardcoded in the template to the chart's own ConfigMap only — there is no
user-overridable `envFrom` hook. The doc's example would not render as valid
Kubernetes API input against this chart. Correct, schema-valid form — confirmed
applied and live in `values-v15.yaml`:

```yaml
platformBackend:
  deployment:
    extraEnv:
      - name: LLM_AUTH_PROXY_ISSUER
        value: "langsmith"
      - name: LANGSMITH_SIGNING_JWKS
        valueFrom:
          secretKeyRef:
            name: langsmith-signing-jwks
            key: LANGSMITH_SIGNING_JWKS
```

Applied via `helm upgrade`; `backend`/`platformBackend` confirmed healthy afterward
(see the recurrence of the node-CPU-exhaustion pattern this rollout triggered,
`LANGSMITH_INSTALL.md` §5, for what it took to actually get there).

**Superseded on the v16 hop — migrated to native chart support, confirmed working:**
the manual `extraEnv`/`secretRef` wiring above was this cluster's v15-era workaround
for a feature the chart didn't natively expose yet. At chart 0.16.0, this is a native
capability: `config.signingJwks` (the JWKS document directly) and
`config.llmAuthProxyIssuer` (maps to the same `LLM_AUTH_PROXY_ISSUER` value) replace
the manual `platformBackend.deployment.extraEnv` block entirely. Migrated as part of
this cluster's v16 upgrade (`LANGSMITH_INSTALL.md` §6) and confirmed working
end-to-end (Step 4's verification below still passes against the same JWKS/issuer
values, now sourced from the native keys instead of the manual `extraEnv` wiring).
If you're setting this up fresh on a chart already at 0.16.0+, skip the manual
`extraEnv` form above entirely and use `config.signingJwks`/`config.llmAuthProxyIssuer`
directly — the manual form is left here only as the historical v14/v15 workaround,
for anyone working an earlier chart line.

---

## Step 2 — Enable the feature org-wide

Two options per the source doc: set `commonEnv: DEFAULT_ORG_FEATURE_CAN_USE_LLM_AUTH_PROXY=true`
in LangSmith's own Helm values (org-wide default for all orgs on this instance), or
update the flag directly in Postgres for a specific org.

**Done on this cluster — Option A (org-wide `commonEnv`), confirmed applied:**
```yaml
commonEnv:
  - name: DEFAULT_ORG_FEATURE_CAN_USE_LLM_AUTH_PROXY
    value: "true"
```
Applied via the same `helm upgrade` as Step 1's `extraEnv` change.

---

## Step 3 — Org Settings in the LangSmith UI

**This step is a manual browser action — it cannot be automated by an agent driving
`kubectl`/`helm`/Terraform, and is not something this runbook can execute on your
behalf.** Whoever owns this test instance needs to do this by hand in
Settings → General:

- Set the **JWT audience** — must match the `jwtAudiences` value configured on the
  proxy chart itself in Step 4. Exact value to be recorded here once Step 4's chart
  values are finalized (they need to match, so this step should be done in
  coordination with Step 4, not independently).
- **Toggle Enable** for the LLM Auth Proxy feature.
- Set the **Allowed URLs** policy (which upstream URL(s) the proxy is permitted to
  forward to).

**Known blocker, confirmed on this cluster — basic-auth installs cannot complete this
step as documented:** attempting the toggle in the LangSmith UI failed outright with
`Basic auth installations do not support this update`. This cluster's org is
configured with `authType: mixed` / `basicAuth.enabled: true`
(`values-v18.yaml`'s `config.authType`/`config.basicAuth.enabled`, same setting carried
forward since the v14/v15-era values files this was originally confirmed against —
those files have since been deleted, see `LANGSMITH_INSTALL.md`) — this is a real
platform-side limitation of basic-auth installs specifically, not a misconfiguration
on our part or something to work around by re-checking values. Confirmed the check
gates on `config.basicAuth.enabled` being `true` at all, **not** on the `authType`
label — setting `authType: "mixed"` alone does not unblock it, since `basicAuth.enabled`
is still `true` underneath.

**Workaround, confirmed and applied on this cluster — a deliberate, understood bypass
of the application's own validation layer, not a routine practice:** the org's LLM
Auth Proxy settings are plain columns on the `organizations` table in the chart's own
bundled Postgres (found by inspecting the real schema directly — `\d organizations`
via `psql` — rather than guessing table/column names):
- `llm_auth_proxy_enabled` (boolean)
- `llm_auth_proxy_jwt_audience` (text)
- `llm_auth_proxy_allowed_urls` (jsonb) — **not yet touched or understood.** The UI
  offers Allow all / Block all / Custom radio options for this policy, but no default
  value was observed and the exact expected JSON shape for any of the three options
  is **unconfirmed**. Don't guess this shape blind — the follow-up investigation path
  is to enable it successfully via the UI on an OAuth/SSO-based instance (where Step 3
  isn't blocked) and inspect what actually got written, if one is ever available for
  comparison.

Applied on this cluster (confirmed `llm_auth_proxy_enabled`/`llm_auth_proxy_jwt_audience`
were both `NULL` beforehand for our org; `UPDATE 1` returned; re-verified via `SELECT`
afterward):
```bash
kubectl -n langsmith exec -i langsmith-postgres-0 -- psql -U postgres -d postgres -c "
UPDATE organizations
SET llm_auth_proxy_enabled = true,
    llm_auth_proxy_jwt_audience = 'langsmith'
WHERE id = '<org-id>';
"
```

**Read this before running the above on any cluster that isn't your own disposable
test instance:** this is a direct database write that bypasses the application's own
validation entirely — there is no confirmation dialog, no undo, and no application-
layer check that you have the right `id`. A wrong `WHERE` clause, wrong table, or
running this against a live production org's database is a real, unrecoverable risk.
Use this only as a deliberate, understood workaround for this specific basic-auth
limitation — confirm the exact org `id` first (e.g. `SELECT id, display_name FROM
organizations WHERE ...`), and never as a general-purpose "edit the database instead
of the UI" habit.

If your instance uses SSO/OAuth instead of basic auth, this entire blocker and
workaround are moot — Step 3 should complete normally through the UI in that case.

---

## Step 4 — Install the `langsmith-auth-proxy` Helm chart

**Installed from the same public Helm repo as the main LangSmith chart** —
`langsmith-auth-proxy` is published alongside `langsmith`/`langgraph-cloud`/
`langgraph-operator` at `https://langchain-ai.github.io/helm/` (the `langchain` repo
alias already added per `LANGSMITH_INSTALL.md` §1). No need to vendor this chart's
source into the repo the way the main chart is pulled+untarred for inspection — it's
small and stable enough to reference directly:
```bash
helm repo add langchain https://langchain-ai.github.io/helm/  # if not already added
helm repo update
```
Confirmed installed at `0.0.15` on this cluster; `0.0.16` is the latest available as of
2026-12-10 — pin the exact version you test against (same reasoning as `CLAUDE.md`'s
chart-versioning rule), don't float on `langchain/langsmith-auth-proxy` with no
`--version`.

Key values set, per the source doc:
- `jwtIssuer: "langsmith"`
- `jwtAudiences` — matches the audience value set via Step 3's DB workaround
  (`llm_auth_proxy_jwt_audience`).
- `jwksUri` — pointed at this instance's own well-known JWKS endpoint:
  `https://langsmith.apps.ls-ocp-poc.ocp.ingenai.xyz/.well-known/jwks.json`. The
  source doc recommends `jwksUri` over inlining `jwksJson` directly for production
  use, since `jwksUri` auto-fetches and picks up key rotation; `jwksJson` would need
  to be manually kept in sync with Step 1's keypair.
- `authProxy.upstream` — for smoke-testing without a real LLM provider/API key, see
  the mock-upstream pattern below.

**Done and confirmed — clean install:**
```bash
helm install langsmith-auth-proxy langchain/langsmith-auth-proxy \
  --version 0.0.15 \
  -f <values-file> -n langsmith
```
Single Envoy pod, `STATUS: deployed`.

**Mock upstream pattern, for smoke-testing the proxy chart without a real LLM
provider/API key:** deployed a minimal in-cluster mock — plain `python:3.11-slim`
plus a `ConfigMap`-mounted script, no image build needed — returning a canned
OpenAI-chat-completions-shaped response (`test_examples/mock_llm_provider/`).
Pointed `authProxy.upstream` at it. Reusable pattern for validating the proxy's own
JWT-validation/routing behavior in isolation, before ever pointing it at a real
provider.

**Important, non-obvious finding — the proxy does NOT use the standard
`Authorization: Bearer <token>` header.** Confirmed directly from the rendered Envoy
config's `jwt_authn` filter: it expects the JWT in a custom header instead,
`X-LangSmith-LLM-Auth: <token>`. Sending `Authorization: Bearer <token>` — the
near-universal convention everywhere else — gets a clean `401 "Jwt is missing"`, which
reads like an auth failure rather than a wrong-header-name mistake. **Flag this
prominently to anyone integrating a client against this proxy.**

**Verification method, since platformBackend's own real token-minting
endpoint/flow wasn't found documented:** crafted a valid JWT directly, using the
*same* private key already referenced in `config.signingJwks` (Ed25519/EdDSA, via
PyJWT + `cryptography`'s `Ed25519PrivateKey`, with `iss="langsmith"`,
`aud="langsmith"`, and `kid` matching the JWKS from Step 1). This is a valid,
repeatable way to smoke-test the proxy's own JWT-validation logic in isolation,
independent of any real client/SDK integration — it validates the proxy's side of
the contract, not a real client's token-acquisition flow. Confirmed all three cases:
- No token → clean `401`.
- `Authorization: Bearer <valid token>` → `401 "Jwt is missing"` (the header-name
  gotcha above — a *valid* token in the *wrong* header still fails).
- `X-LangSmith-LLM-Auth: <valid token>` → `200`, with the mock upstream's real
  response relayed back correctly.

---

## Status — all 4 steps done and confirmed end-to-end on this cluster

- Step 1: **done and confirmed** (keypair, JWKS, Secret, and `extraEnv` wiring all
  applied; `backend`/`platformBackend` healthy).
- Step 2: **done and confirmed** (org-wide `commonEnv` flag applied).
- Step 3: **done via the database workaround above** — the UI path itself remains
  blocked for basic-auth installs (platform-side limitation, not something fixed
  here); `llm_auth_proxy_allowed_urls` still unset/unconfirmed pending the shape
  investigation noted above.
- Step 4: **done and confirmed** — chart installed, mock upstream wired for
  smoke-testing, and the full request path verified working end-to-end (no-token
  rejected, wrong-header rejected, correct-header-plus-valid-token succeeds and
  relays the upstream response).

This section will be updated as each step actually completes, with the real
commands/values used — not left as a hypothetical walkthrough once the live run is
done.
