---
title: "AlloyDB Setup"
description: "POC runbook for swapping this module's in-cluster LangSmith Postgres for GCP AlloyDB."
provider: "ocp"
type: "guide"
---

# AlloyDB Setup — External Postgres POC for Self-Hosted LangSmith

**CURRENT LIVE STATE OF THIS TEST CLUSTER, READ THIS FIRST: this cluster is NOT
running against AlloyDB.** The POC below was completed, fully verified (§4–§7), then
**deliberately reverted and decommissioned** (§9) once it had proven what it set out
to prove. This cluster is back on the chart's bundled in-cluster Postgres, and the
AlloyDB cluster/instance in GCP have been deleted. Everything in §1–§8 describes real
work that was actually done and independently verified — it is not hypothetical — but
it does **not** describe this cluster's current state. Treat this doc as a
**reproducible runbook** (proven to work, safe to run again from scratch), not as a
live architecture description of what's currently deployed here.

Standalone runbook for a POC swapping this module's LangSmith Postgres backend from
the chart's own bundled in-cluster StatefulSet over to GCP AlloyDB. This is a
distinct, optional POC, not a core install step — see `LANGSMITH_INSTALL.md` for the
base LangSmith install this depends on. Being kept current in near-real-time as the
POC actually proceeded — real commands/output, not paraphrased summaries, matching the
convention of `LLM_AUTH_PROXY_SETUP.md`/`OBSERVABILITY_SETUP.md`.

**A customer-facing version of this doc exists** for Bank of America
(`accelerate_customers/Bank of America - PS Accelerate & Foundation Delivery/
PS_Technical/Meetings/09-24-2026/alloydb_setup_bofa.md`) — generic, no
test-cluster-only hacks or internal file references, placeholders instead of real
hostnames/IPs/project names. That doc is unaffected by this cluster's revert — it was
always written as a standalone "how to migrate" runbook, not tied to this cluster's
live state.

**End goal (achieved):** a reproducible runbook covering cluster/instance
provisioning, the actual data migration (`pg_dump`/`pg_restore` with a real
verification step, not just a clean exit code), the Helm values cutover, end-to-end
POC verification (pods healthy, real UI login, a trace round-trip, and a full
9-feature sweep), and — since this was a POC, not a permanent change — a clean,
verified revert and teardown.

---

## 1. Context and decisions so far

- **Project:** `langchain-test-387119` (already `gcloud`-authenticated as
  `dzmitry.dubarau@langchain.dev`).
- **Target cluster:** this module's OCP SNO cluster, on an Azure VM (nested-KVM
  simulated baremetal), public IP `172.190.163.75` — this is the IP that needs to
  reach AlloyDB, since the cluster itself is external to GCP.
- **Public IP, not private-IP/VPC-peering:** AlloyDB's private-IP path requires VPC
  peering into GCP, which can't reach an external Azure VM directly without a
  VPN/interconnect. Using AlloyDB's **Public IP** option instead —
  `--assign-inbound-public-ip=ASSIGN_IPV4` plus
  `--authorized-external-networks=172.190.163.75/32` on the instance — is the
  simplest path for a cluster living entirely outside GCP, with no VPN/interconnect
  to stand up just for this POC.
- **Network:** confirmed the project's `default` VPC already has Private Service
  Access configured (`default-ip-range`, `10.102.16.0/20`, peered to
  `servicenetworking.googleapis.com`). AlloyDB clusters require a `--network` even
  when the instance itself uses public IP — this existing PSA range meant no new
  range had to be provisioned just for this POC.
- **Source-of-truth correction — which Postgres this POC actually migrates:** the
  database LangSmith actually connects to is the chart's **own bundled Postgres
  subchart** (`langsmith-postgres-0` StatefulSet, `langsmith` namespace, secret
  `langsmith-postgres` → `POSTGRES_DATABASE_URI` → the `langsmith-backend` deployment
  env). This is a **different** thing from `infra/modules/postgres`'s
  Terraform-managed `postgres-0` pod in the separate `postgres` namespace — that one
  is a distinct, currently-unused resource left over from earlier Tier-2 (external
  Postgres) testing and is not what this migration touches. Don't conflate the two.
- **Postgres version — corrected, not just matched:** an earlier assumption that the
  bundled subchart runs Postgres 16 (based on `infra/modules/postgres/variables.tf`'s
  image default — the *unrelated* Terraform module above) was wrong. The bundled
  subchart LangSmith actually uses is confirmed **Postgres 14.7**, directly from
  `pg_dump`'s own header line: `Dumped from database version: 14.7 (Debian
  14.7-1.pgdg110+1)`. AlloyDB itself was still provisioned as `POSTGRES_16` (§3) —
  this is a real, deliberate cross-major-version migration (14 → 16), not a
  same-version swap as originally assumed. Nothing in the migration below turned out
  to need a version-specific fix because of this, but don't repeat the "matched
  version" framing this doc originally had — it was wrong.
- **Password handling:** generated via
  `python3 -c "import secrets; print(secrets.token_urlsafe(24))"`, stored at
  `infra/.alloydb_password` (`chmod 600`), added to `.gitignore` (confirmed via
  `git check-ignore -v infra/.alloydb_password`) — same pattern as this module's
  existing `.pg_password`/`.api_key_salt`/etc. (`CLAUDE.md`, Secrets and state). The
  real value is never written into this doc — only the file path and generation
  command, so this doc stays safe to keep around/share once genericized.
- **Auth model confirmed compatible with the chart as-is:** AlloyDB uses standard
  Postgres username/password auth (the built-in `postgres` superuser, or additional
  roles) — the exact same shape LangSmith's `backend.postgres.*` Helm values already
  expect (host/port/user/password/database). No config-*shape* change needed on the
  LangSmith side for this swap, just new connection values pointed at AlloyDB instead
  of the in-cluster Service.

---

## 2. Provisioning gotchas hit so far

**`password.enforce_complexity` is required once public IP is enabled, not just
recommended:**
```
INVALID_ARGUMENT: password complexity flag password.enforce_complexity is required
when public IP is enabled
```
Fix: add `--database-flags=password.enforce_complexity=on` to the
`gcloud alloydb instances create` call. This isn't optional once
`--assign-inbound-public-ip=ASSIGN_IPV4` is set — the create call fails outright
without it, not a warning to address later.

**Region capacity — `us-central1` failed after a long wait, not immediately:**
```
Invalid resource state for "": Location "us-central1" does not have enough
resources available to fulfill the request. Try again later or choose a different
location
```
This surfaced only after cluster creation had been running a while, not as a
same-second rejection — don't assume a region choice is fine just because the
initial `gcloud alloydb clusters create` call itself returns without error. Cleaned
up the failed cluster before retrying elsewhere:
```bash
gcloud alloydb clusters delete ls-ocp-poc-alloydb --region=us-central1 --force --quiet
```
**`us-east1` worked** — see §3 for the full provisioning commands used there. Keeping
both region results here rather than only the working one, since the `us-central1`
failure is itself a real, reproducible data point (capacity, not a config mistake on
our part) worth knowing about if this doc is ever followed again.

---

## 3. Provisioning — done, instance `READY`, connectivity confirmed

**Cluster + instance created in `us-east1`:**
```bash
gcloud alloydb clusters create ls-ocp-poc-alloydb \
  --region=us-east1 \
  --network=default \
  --password="$(cat infra/.alloydb_password)" \
  --database-version=POSTGRES_16

gcloud alloydb instances create ls-ocp-poc-primary \
  --cluster=ls-ocp-poc-alloydb \
  --region=us-east1 \
  --instance-type=PRIMARY \
  --cpu-count=2 \
  --assign-inbound-public-ip=ASSIGN_IPV4 \
  --authorized-external-networks=172.190.163.75/32 \
  --ssl-mode=ENCRYPTED_ONLY \
  --database-flags=password.enforce_complexity=on
```

**Instance state: `READY`.** Public IP `104.196.49.140` — this is the address that
matters for this doc; the instance also has a private/internal IP (`10.102.23.2`)
which is **not** reachable from outside GCP and is not the one LangSmith will connect
through.

**Connectivity verified from the actual client that matters — the Azure VM itself
(`172.190.163.75`), not just from wherever `gcloud` happens to run** — this is the
only authorized network on the instance, so this is the real end-to-end path check,
not a proxy for it:
```bash
ssh -i ~/.ssh/id_rsa azureuser@172.190.163.75 \
  "PGPASSWORD='<alloydb password>' psql 'host=104.196.49.140 port=5432 dbname=postgres user=postgres sslmode=require' -c 'select version();'"
```
Real output:
```
PostgreSQL 16.14 on x86_64-pc-linux-gnu, compiled by Debian clang version 12.0.1, 64-bit
```
Confirms: AlloyDB is genuinely running Postgres 16 as provisioned (**note:** §1's
correction applies here too — this is *not* the same version as the bundled subchart
this POC migrates from, which is 14.7; the migration is a real cross-major-version
move, see §1), SSL is actually enforced (`sslmode=require` succeeded, not just
accepted as an unenforced option), and plain username/password auth works end-to-end
through the public-IP path.

**Client tooling note:** the Azure VM had no `psql` installed —
`sudo apt-get install -y postgresql-client` was needed first. That pulled in
`postgresql-client-14`'s `libpq5` — this is fine; `libpq` is protocol-compatible
across server versions, so the *client* package version doesn't need to match the
*server*'s version 16.

---

## 4. Data migration — done and verified end-to-end

**Real gotcha hit and fixed — archive-format version mismatch, not a data problem:**
the first dump attempt used custom/binary format (`-Fc`) from a local machine's
`pg_dump` (Postgres 18.3 client, `brew`-installed libpq). Restoring that dump on the
Azure VM failed outright:
```
pg_restore: error: unsupported version (1.16) in file header
```
The VM's `pg_restore` (from `postgresql-client-14`, installed earlier just to get
`psql` working — §3) is too old to read a v18-generated archive's TOC format. Fixed
by redumping in **plain SQL format** instead (`-Fp` / `--format=plain`), which
sidesteps archive-format versioning entirely since it's just SQL text piped through
`psql` rather than a versioned binary container. **General lesson:** either match
`pg_dump`/`pg_restore` client versions on both ends, or just default to plain-format
dumps for any cross-version/cross-machine migration to sidestep this class of
problem outright.

**Exact working commands:**
```bash
# Dump (from a machine with kubectl access to the source cluster, via port-forward):
kubectl -n langsmith port-forward svc/langsmith-postgres 15432:5432 &
PGPASSWORD="$(kubectl -n langsmith get secret langsmith-postgres -o jsonpath='{.data.password}' | base64 -d)" \
  pg_dump -h 127.0.0.1 -p 15432 -U postgres -d postgres --no-owner --no-privileges -Fp -f langsmith-postgres.sql

# Transfer to the Azure VM (the only IP authorized on the AlloyDB instance):
scp -i ~/.ssh/id_rsa langsmith-postgres.sql azureuser@172.190.163.75:/tmp/

# Create a clean target database on AlloyDB, then restore:
ssh -i ~/.ssh/id_rsa azureuser@172.190.163.75 \
  "PGPASSWORD='<alloydb password>' psql 'host=104.196.49.140 port=5432 dbname=postgres user=postgres sslmode=require' -c 'CREATE DATABASE langsmith;'"
ssh -i ~/.ssh/id_rsa azureuser@172.190.163.75 \
  "PGPASSWORD='<alloydb password>' psql 'host=104.196.49.140 port=5432 dbname=langsmith user=postgres sslmode=require' -v ON_ERROR_STOP=0 -f /tmp/langsmith-postgres.sql"
```

**One error during restore that is benign — document it so it isn't mistaken for a
real failure on a repeat run:**
```
ERROR: unrecognized configuration parameter "transaction_timeout"
```
Newer `pg_dump` (17+/18) emits a `SET transaction_timeout = 0;` preamble line that
doesn't exist as a GUC on Postgres 16 (AlloyDB's version here). It's a session-level
`SET`, not a schema/data statement — the restore is unaffected. Confirmed benign via
the full verification below, not just assumed.

**Verification performed — real commands/output, not a clean exit code alone:**
- Base-table count (`information_schema.tables` filtered to
  `table_schema='public' AND table_type='BASE TABLE'` — excludes views): source
  **248**, target **248** — exact match.
- Full table-name diff (same filtered query, sorted, diffed both sides): **zero
  differences**.
- Row-count spot checks on real tables: `tenants` 1/1, `api_keys` 2/2, `feedbacks`
  **2745/2745** — an exact match on a non-trivial count is real evidence actual row
  data moved, not just schema.
- Extensions present on target: `btree_gin`, `btree_gist`, `citext`, `pg_trgm`,
  `pgcrypto` — all confirmed present and installed, matching source.
- **AlloyDB-native extras, not something migrated — don't mistake these for missing
  or extra LangSmith objects:** `google_columnar_engine`, `google_db_advisor`,
  `google_ml_integration`, `hypopg` are AlloyDB's own bundled extensions, present on
  the target regardless of what was migrated.

**A real trap worth flagging explicitly, since it looks alarming at first glance:** a
*naive*, unfiltered `information_schema.tables` count (no `table_type` filter) shows
**250 source vs. 301 target** — a 51-table gap that looks like missing/extra data.
It isn't: the gap is entirely AlloyDB's own extension-added views living in the
`public` schema, not anything related to this migration. **Always filter to
`table_type='BASE TABLE'`** when comparing source vs. target table counts on
AlloyDB specifically, or this false alarm will recur on every future comparison.

---

## 5. Helm values cutover — done and verified against the running app, not just `helm status`

**Chart config key — corrected, not `backend.postgres.*` as originally guessed.**
Confirmed directly from `helm show values langchain/langsmith --version ~0.16.0`: the
real key is a **top-level** `postgres.external.*` block:
```yaml
postgres:
  external:
    enabled: false        # true disables the bundled StatefulSet/Service entirely — chart's own comment says so
    host: ""
    port: "5432"
    user: "postgres"
    password: "postgres"
    database: "postgres"
    schema: "public"
    connectionUrl: ""              # if set, overrides all the above
    connectionUrlSecretKey: "connection_url"
    existingSecretName: ""
    iamAuthProvider: ""            # "gcp"/"aws"/"azure" — IAM auth option, not used here, plain user/password instead
    customTls: false
```
**No explicit `sslmode` field anywhere in this block** — worth flagging clearly,
since it's a natural thing to go looking for when setting up TLS and it simply isn't
there; TLS behavior here is controlled entirely through the connection URL itself
(see below), not a dedicated chart key.

**Real finding on TLS — a deliberate, documented POC scope limit, not a hidden
gap:** `sslmode=verify-ca`/`verify-full` both failed against AlloyDB's public IP with
```
root certificate file ".../root.crt" does not exist
```
AlloyDB's server cert isn't signed by a public CA, and unlike Cloud SQL there's no
simple `gcloud alloydb ... get-ca-cert`-style one-liner — the only supported way to
fetch it is a REST `connectionInfo` API call, not explored further for this POC.
Worked around cleanly for POC purposes: baked `sslmode=require` directly into the
connection URL. This still encrypts the connection (and AlloyDB enforces encryption
regardless, via the instance's own `--ssl-mode=ENCRYPTED_ONLY` setting from §3) —
what it does **not** do is verify the server's certificate identity. State this
plainly as "connection is encrypted, but the server's certificate identity isn't
verified" wherever this setup is referenced — full `verify-full` support is a
legitimate follow-up (see Status below), not a silently-skipped step.

**Exact steps taken:**
1. Created the connection-URL Secret **out-of-band** (`kubectl`, never committed to
   git — same "real secrets never touch a checked-in file" discipline as this
   module's other secret handling):
   ```bash
   kubectl -n langsmith create secret generic langsmith-postgres-alloydb \
     --from-literal=connection_url="postgresql://postgres:<password>@104.196.49.140:5432/langsmith?sslmode=require"
   ```
2. Added to `helm/values/values-v16.yaml` (safe to include verbatim here — no real
   secret material in it, only the Secret's name/key):
   ```yaml
   postgres:
     external:
       enabled: true
       existingSecretName: "langsmith-postgres-alloydb"
       connectionUrlSecretKey: "connection_url"
     statefulSet:      # unchanged, now inert — left in place, harmless, needed again if ever reverted
       podSecurityContext:
         runAsUser: 0
       securityContext:
         privileged: true
   ```
3. **Dry-run first, and actually inspected the rendered output before applying
   live** — `helm upgrade --install ... --dry-run`, then grepped the rendered
   manifests to confirm (a) the main `postgres` StatefulSet was genuinely gone from
   the render (the only remaining `kind: StatefulSet` named `postgres`-something
   belonged to Polly's own separate, unrelated bundled Postgres — correctly left
   untouched), and (b) exactly 4 backend-side container specs now reference
   `secretKeyRef.name: langsmith-postgres-alloydb` / `key: connection_url`. **Keep
   this dry-run-then-grep pattern as the standard way to do a cutover like this** —
   not "run `helm upgrade` and hope."
4. Applied live:
   ```bash
   helm upgrade --install langsmith langchain/langsmith \
     --namespace langsmith --version 0.16.33 \
     -f values.yaml -f values-v16.yaml -f langsmith-secrets.auto.yaml \
     --wait --timeout 15m
   ```
   → `STATUS: deployed`, revision 17.

**Verification performed beyond trusting Helm's own status:**
- `kubectl -n langsmith get pods`: every pod `1/1 Running`, 0 restarts on all
  backend-family pods (fresh, ~4–5 min old matching the upgrade time) — no crash
  loop.
- Confirmed the old bundled `langsmith-postgres-0` pod is genuinely **gone**, not
  just scaled down — no longer listed by `kubectl get pods` at all.
- Grepped backend logs for `postgres`/`error`/`connect` — nothing.
- **The real proof, run directly against AlloyDB, not through the app:**
  ```sql
  SELECT count(*) FROM pg_stat_activity WHERE datname='langsmith';
  ```
  → **13 active connections** from the langsmith pods — confirms the backend is
  genuinely talking to AlloyDB right now, not just that pods started successfully.

This closes out the "full swap-in" scope of this POC on this test cluster.

---

## 6. Functional verification — real login + trace round-trip, writes confirmed through AlloyDB

Everything through §5 proved the backend can *connect* to AlloyDB. This section
proves the actual application workflow — auth, and a real trace write — works
end-to-end through it.

**Real login, proving the migrated password hash actually works:** admin email is
whatever's in the migrated `users` table (confirmed via direct query —
`dzmitry.dubarau@langchain.dev` on this cluster); password comes from
`infra/secrets.auto.tfvars`'s `langsmith_admin_password` key (real value never
written into this doc, same convention as every other secret referenced here).

**Login is real HTTP Basic Auth, not a JSON body** — worth stating explicitly since
every other endpoint on this API is REST/JSON, and it's a natural but wrong
assumption to carry that pattern into the login endpoint too:
```bash
curl -sk -X POST https://<host>/api/v1/login -u "<email>:<password>"
```
→ `{"access_token": "<jwt>"}`, `HTTP 200`. Login succeeding here is itself a real
functional proof the migrated password hash in AlloyDB is intact and correct — auth
would not succeed against a corrupted or incomplete migration.

**Real gotcha: a valid JWT alone isn't enough for org-scoped endpoints.** First
attempt to create a personal access token with just `Authorization: Bearer <jwt>`
got:
```
401 {"detail":"Invalid token"}
```
Root cause, confirmed via the OpenAPI spec's `securitySchemes` (not guessed): Bearer
auth for org-scoped APIs also requires an `X-Organization-Id` (or `X-Tenant-Id`)
header alongside it. Fixed by fetching the org ID directly from AlloyDB
(`SELECT id FROM organizations LIMIT 1;`) and adding
`-H "X-Organization-Id: <id>"`. With both headers,
`POST /api/v1/orgs/current/personal-access-tokens` → `HTTP 200`, a real
`lsv2_pt_...` key returned.

**Real trace round-trip via the LangSmith Python SDK** (not just `curl` — this is
the actual customer-facing usage pattern):
```python
import requests
# self-signed cert on this test cluster — same class of workaround used
# throughout this session's other scripts
_orig = requests.Session.request
def patched(self, *a, **kw):
    kw["verify"] = False
    return _orig(self, *a, **kw)
requests.Session.request = patched

from langsmith import traceable, Client
client = Client()

@traceable(name="alloydb_poc_test_run")
def hello(x):
    return f"echo: {x}"

hello("alloydb-migration-check")
client.flush()
```
Env: `LANGSMITH_API_KEY=<pat above>`, `LANGSMITH_ENDPOINT=https://<host>/api/v1`,
`LANGSMITH_TRACING=true`, `LANGSMITH_PROJECT=alloydb-poc-verification`. Ran clean —
**zero** `Failed to multipart ingest` errors (the same error class that caught a
real bug during the earlier observability load-test work — here its *absence* is
the positive signal, not something to go looking for).

**Verification of where the data actually landed — the real point of this test:**
1. Queried AlloyDB **directly** for the new project:
   ```sql
   SELECT id, name, start_time FROM tracer_session WHERE name='alloydb-poc-verification';
   ```
   → returned a real row with a timestamp matching the test run exactly. This is the
   definitive proof of a live **write** path through AlloyDB — everything before
   this point had only proven reads/connections.
2. Queried the real LangSmith **REST API** (not the DB directly) for the same
   project:
   ```
   GET /api/v1/sessions?name=alloydb-poc-verification
   ```
   with the PAT via the `x-api-key` header → `HTTP 200`, returned the session with
   `last_run_start_time` populated — confirms the **full stack** (SDK → backend →
   AlloyDB write → API read path) works end-to-end, not just that one layer works in
   isolation.

**This closes out the full POC scope** — provisioning, connectivity, migration with
verified row counts, Helm cutover with verified live connections, and functional
login + trace round-trip with verified writes-and-reads-through-the-API are all
confirmed on this test cluster.

**Secret-hygiene reminder — do this, don't skip it:** this POC generated real
sensitive material along the way — PAT keys, JWTs, cookies, dry-run output that may
have echoed connection strings. Delete any local file holding a raw PAT/JWT/password
once done testing (`rm` them explicitly) rather than leaving them lying around on
disk — same discipline this module already applies to `.pg_password`/`.alloydb_password`/
etc. (`CLAUDE.md`, Secrets and state).

---

## 7. Full feature sweep — every Postgres-touching feature, not just one trace

§6 confirmed one workflow (trace round-trip). Per explicit ask to test "anything that
touches postgres from langsmith configuration," this went further: a reusable,
parameterized script exercises every LangSmith feature backed by Postgres, not a
one-off test.

**Script:** `terraform/modules/ocp/test_examples/feature_sweep.py` — takes `--pat`
and `--base-url`, so it can be pointed at any LangSmith instance (including a future
run against a customer's cluster), plus `--insecure` (self-signed test clusters) and
`--skip-invite` (skip the known-limitation check documented below).

**Results against this AlloyDB-backed cluster — 8 of 9 genuinely work end-to-end via
the SDK/API (not direct DB inserts); the 9th is a known limitation unrelated to
AlloyDB. This covers every Postgres-touching feature category asked for: auth,
orgs/members, projects/traces, datasets, examples, prompts, feedback, annotation
queues, sharing, offline experiments, and online experiments/rules.**

1. **Trace round-trip** — OK (re-confirmed; same as §6).
2. **Dataset + examples** — OK. `client.create_dataset()` +
   `client.create_examples()` (2 examples). Verified directly in AlloyDB — **real
   table names, not the obvious guess:** not a table literally named
   `example`/`hub_repo` — the actual tables are `dataset`, plus
   `examples_latest`/`examples_log`/`examples_tagged` for examples and
   `hub_repos`/`hub_commits` for prompts. Worth documenting the real names
   explicitly since guessing them from the feature name gets it wrong.
3. **Prompt push/pull** — OK. `client.push_prompt()` + `client.pull_prompt()`.
   Verified via a real row in `hub_repos` with matching `repo_handle`.
4. **Feedback** — OK. `client.create_feedback()` against a real run id fetched via
   `client.list_runs()`. This is a distinct check from the bulk-migrated
   `feedbacks` table (2745 rows migrated in §4) — this confirms **new** feedback
   writes work post-cutover, not just that old migrated rows are still queryable.
5. **Annotation queue** — OK. `client.create_annotation_queue()` +
   `client.add_runs_to_annotation_queue()`.
6. **Shared run link** — OK. `client.share_run()` + `client.run_is_shared()` —
   confirms the public-sharing feature's Postgres-backed state works.
7. **Offline experiment (dataset evaluation)** — OK. `client.evaluate(target_fn,
   data=dataset_id, evaluators=[exact_match], experiment_prefix=...)` — LangSmith's
   real "run an eval over a dataset" feature. Verified in AlloyDB: creates a
   genuinely distinct `tracer_session` row from a normal project — one with
   `reference_dataset_id` actually populated, correctly pointing back at the
   dataset created in step 2:
   ```
   id: bb4b19dd-8440-44af-b1bd-0675999f94b5
   name: feature-sweep-experiment-efa6312d-710059dc
   reference_dataset_id: f91e498c-a4c8-4344-b621-a802c40340aa   (matches step 2's dataset)
   ```
8. **Online experiment (automation rule / online evaluator)** — OK, via REST
   (`POST /api/v1/runs/rules`). Product name is Rules/online evaluators — "run
   evaluators automatically on incoming traces." Only `display_name` and
   `sampling_rate` are actually required per the OpenAPI schema;
   `session_id` was included to scope the test to a real project but is **not**
   itself a required field — worth knowing both facts. Verified directly in
   AlloyDB with the **real table name, not an obvious guess**: `run_rules` (not
   `rules` or `automation_rules`), with matching `id`/`display_name`/`session_id`:
   ```
   id: f5e6985c-6c9d-4cad-ab98-81d13dd0b3f3
   display_name: feature-sweep-rule-efa6312d
   session_id: 567f2a5b-f60e-4fc1-b0c3-5bfbd246c2c9   (matches step 1's project)
   ```
   **Scope limit, stated explicitly:** there's a whole family of related
   partitioned tables tracking rule *executions* over time
   (`run_rules_applications`, `run_rules_applications_batches_<date>`,
   `run_rules_applications_runs_<date>`, `run_rules_backfills`) — this check only
   confirmed the rule **definition** lands correctly, not a full execution cycle
   (which would need real trace volume flowing through it over time, out of scope
   for this POC's timeframe). Confirmed-working-for-creation, not fully exercised
   end-to-end through actual automated runs.
9. **Member invite — a real, non-AlloyDB-related limitation, documented explicitly
   so it isn't mistaken for a migration bug:**
   `POST /api/v1/orgs/current/members` returns `HTTP 500
   {"detail":"Internal server error"}` — a generic body with no useful detail on its
   own. Root-caused via the actual backend pod logs (not guessed): the real
   traceback shows `NotImplementedError('Not implemented for basic auth.')` raised
   in `invite_user_to_org`, `smith-backend/app/models/identities/crud.py`. **This is
   a hard-coded chart/application limitation on basic-auth installs specifically —
   unconditional on auth mode, not a validation issue** (changing the invited email
   address does not change the outcome). Completely unrelated to AlloyDB or this
   migration; don't chase it as a migration bug on a future run.

Re-run end-to-end after adding checks 7 and 8: clean `exit 0` across all 9 checks
(7 genuine `OK` + 1 correctly-classified known limitation + the resolved offline/
online experiment additions). This is the final scope of the script — no further
sweep expansions planned.

**Important nuance about the script's own reporting — read this before trusting its
output blindly on a future run:** the script's summary **cannot** detect item 9's
actual root cause on a remote instance without backend pod-log access — the API
response body alone doesn't expose the traceback. The script labels this case
"LIKELY KNOWN LIMITATION" (based on the `500` + generic-body signature) rather than
a hard `FAILED`, and says so in its own output — it is a heuristic guess, not a
confirmed diagnosis. **Anyone running this against a different cluster (e.g. a
future run against a customer's own instance) should check that cluster's own
backend logs directly to confirm the same root cause, rather than trusting the
script's label as already-proven.**

---

## 8. Status — POC complete on this test cluster

- [x] Project/auth confirmed, network/PSA range confirmed reusable, password
      generated and gitignored. (Postgres version note: corrected in §1 — this is a
      genuine 14→16 cross-major-version migration, not a matched-version swap.)
- [x] AlloyDB cluster + instance provisioned (`us-east1`, after a capacity failure in
      `us-central1`) and reachable — connectivity confirmed end-to-end from the
      actual Azure VM client, not just from `gcloud`'s own view of instance health.
- [x] Data migration (`pg_dump`/`pg_restore` + verification) — **done**, verified via
      exact base-table-count match (248/248), zero table-name diffs, and an exact
      non-trivial row-count match (`feedbacks` 2745/2745). See §4.
- [x] Helm values cutover (`postgres.external.*`, corrected from the original
      `backend.postgres.*` guess) → in-cluster Postgres Deployment gone, backend
      confirmed talking to AlloyDB via a direct `pg_stat_activity` connection count
      (13 active). See §5.
- [x] End-to-end functional check — **done**: real Basic-Auth login against the
      migrated password hash, a personal access token issued (with the
      `X-Organization-Id` header gotcha resolved), a real SDK trace write, and both
      a direct-AlloyDB read (`tracer_session` row) and a real API read
      (`GET /api/v1/sessions`) confirming the write landed and is queryable through
      the full stack. See §6.
- [x] Full feature sweep — **done, final**: 8 of 9 Postgres-backed features
      confirmed working via a reusable, parameterized script
      (`test_examples/feature_sweep.py`) — datasets/examples, prompt push/pull,
      new feedback writes, annotation queues, shared-run links, offline experiments
      (dataset evaluation), and online experiments (automation rules) all verified
      via the SDK/API plus a direct AlloyDB row check (including confirming the
      real, non-obvious table names `examples_latest`/`hub_repos`/`run_rules`). The
      9th (member invite) is a confirmed, source-traceback-verified basic-auth
      limitation, unrelated to AlloyDB. No further sweep expansions planned. See §7.
- [ ] Full `sslmode=verify-full` (server certificate identity verification) —
      **remaining open follow-up, not resolved.** Requires fetching AlloyDB's CA
      cert via its REST `connectionInfo` API (no `gcloud` one-liner exists for this,
      unlike Cloud SQL). Current state is "encrypted, identity unverified"
      (`sslmode=require`), a deliberate POC scope limit, not a silent gap.
- [x] Customer-facing (BofA) version spun off from this doc — drafted, reviewed
      before it lands in their folder (see below).

**Overall: POC scope complete on this test cluster.** The only remaining open item
is `verify-full` TLS (§6's TLS note) — everything else in the original ask
("test if our cluster will work with AlloyDB, migrate data, and verify — including
every Postgres-touching feature, not just tracing") is done and independently
verified at every layer, not just accepted on a clean exit code.

**Once this was confirmed, the POC was deliberately reverted and torn down — see §9.
This cluster is no longer running against AlloyDB.**

---

## 9. Revert to bundled Postgres and AlloyDB decommission

Per explicit instruction once the POC above was confirmed successful ("swap to the
old instance we had bundled one and let's decommission AlloyDB from GCP") — this was
always a POC, not a permanent architecture change, and this section closes it out.

### 9a. Reverting the Helm values — a real, worth-documenting gotcha

Reverting `values-v16.yaml` (removing the `postgres.external.*` block entirely,
restoring the bundled-Postgres-only config — the SCC `statefulSet` workaround stayed
unchanged) does **not** cleanly round-trip on its own. **This is a fresh variant of
the same class of problem as the pre-upgrade-hook-ordering issue already documented
in `LANGSMITH_INSTALL.md` §5** — a resource another resource depends on isn't there
yet when a pre-upgrade hook needs it, just applied here to a different resource type
(a Secret and a StatefulSet/Service, not the ClickHouse dependency case already
documented there).

**Root cause:** when the cutover to AlloyDB happened (§5), Helm deleted the
chart-managed `langsmith-postgres` Secret, since its template is conditional on
`external.enabled: false`. On revert, the `backend-backfill-check` pre-upgrade hook
needs that Secret to exist — but pre-upgrade hooks run **before** the main templates
(including the Secret and the postgres StatefulSet/Service) are applied. Chicken-and
-egg failure:
```
CreateContainerConfigError: secret "langsmith-postgres" not found
```

**Fix — the same "manually pre-create what the hook needs, then reconcile Helm's
ownership of it" pattern, applied one level deeper than before:**
1. Manually created the `langsmith-postgres` Secret first, using the chart's own
   deterministic default values for the bundled instance
   (`postgres.external.user`/`.password`/`.database` all default to the literal
   string `"postgres"` in this chart version — confirmed via the chart's own
   `templates/postgres/secrets.yaml` template logic, not guessed; also confirmed no
   values file in this repo ever overrode those defaults, so this matches what was
   actually used at the original `initdb` time too, not a fresh/different identity).
2. That alone wasn't sufficient — the hook then failed on DNS resolution:
   ```
   socket.gaierror: Name or service not known
   ```
   for `langsmith-postgres.langsmith.svc.cluster.local`, because the Service/
   StatefulSet themselves didn't exist yet either — same ordering problem, one level
   deeper. Fixed by extracting the postgres `ServiceAccount`/`Service`/`StatefulSet`
   manifests from a `helm upgrade --dry-run=client` render and `kubectl apply`-ing
   them directly, ahead of the real `helm upgrade`.
3. Retrying `helm upgrade` then failed with:
   ```
   exists and cannot be imported into the current release: invalid ownership metadata
   ```
   Fixed by `kubectl annotate`/`label`-ing all 4 manually-created resources
   (ServiceAccount, Service, StatefulSet, Secret) with
   `meta.helm.sh/release-name`/`release-namespace` and
   `app.kubernetes.io/managed-by: Helm`, so Helm recognizes them as its own instead
   of refusing to adopt them.
4. Retrying again hit a **StatefulSet field-ownership conflict**
   (`conflicts with "kubectl-client-side-apply"` on `volumeClaimTemplates` and CPU
   requests — a direct consequence of having applied it via plain client-side
   `kubectl apply` in step 2). Fixed with
   `helm upgrade --server-side=true --force-conflicts` (**note:** this Helm version's
   `--server-side` flag takes a string value — passing it bare errors with
   `invalid/unknown release server-side apply method: --wait`, since the next flag
   gets consumed as its value).
5. Final upgrade succeeded — `STATUS: deployed`, revision 20.

### 9b. Verification — proving no data loss, not just trusting `STATUS: deployed`

Same discipline as the rest of this POC — a clean Helm status alone is not enough:

- All pods `1/1 Running`, 0 restarts.
- **Critical proof of no data loss:** `langsmith-postgres-0`'s own startup log reads
  `"PostgreSQL Database directory appears to contain a database; Skipping
  initialization"` — confirms it reattached to the pre-existing PVC
  (`data-langsmith-postgres-0`) rather than starting fresh. **This works because
  PVCs are decoupled from StatefulSet lifecycle** — Helm/Kubernetes never deleted the
  PVC while `external.enabled` was `true` and the bundled StatefulSet didn't exist,
  it just sat there unattached, ready to be reattached on revert.
- `SELECT count(*) FROM organizations;` on the now-bundled instance → `1` — the
  original pre-migration org data, confirming this is genuinely the same database
  reattached, not an empty reinitialization that happens to look healthy.
- `pg_stat_activity` → 12 active connections from the app — confirms the backend is
  really connected to it again, not just that the pod is `Running`.

### 9c. AlloyDB decommission in GCP — confirmed, not just command-exit-code

```bash
gcloud alloydb clusters delete ls-ocp-poc-alloydb --region=us-east1 --force --quiet
```
Re-ran `gcloud alloydb clusters list` for **both** `us-east1` (where it was
provisioned) and `us-central1` (the region originally attempted before the capacity
failure in §2) → **0 items in both** — genuinely gone in both regions, not just
believed gone from a single check.

**Cleanup completed:**
- Kubernetes Secret `langsmith-postgres-alloydb` deleted.
- Local `infra/.alloydb_password` file deleted.
- All temporary files generated during the revert process removed.

**Closing status: this cluster is back on the chart's bundled in-cluster Postgres.
No AlloyDB infrastructure remains in GCP for this project.** Everything in §1–§8
remains an accurate, reproducible account of what was done and verified — it's just
no longer this cluster's current state.

**For BofA specifically:** if a revert of their own AlloyDB (or any external-Postgres)
migration is ever needed, the two principles that made this revert safe are worth
keeping in mind — a PVC persists independently of the StatefulSet/values-file
changes around it (§9b), and re-enabling a resource a pre-upgrade hook depends on can
hit the same ordering problem the hook itself already has, just for a different
resource type (§9a) — both explained in full above; no need to duplicate the
blow-by-blow in their own doc, just point back here if it comes up.

This section and the ones above will be updated in place as real commands/output
land — not left as a hypothetical walkthrough once the POC concludes.
