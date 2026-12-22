# smithtop

> **Status:** read-only dashboard, run against live GKE, EKS and OKD installs; EKS with a least-privilege role, Cloud SQL proxy matching and AlloyDB are not checked yet (see [Status](#status)).

A read-only, glances-style terminal dashboard for any self-hosted LangSmith install.

You give it four things: the **cloud**, the **cluster's control-plane endpoint**,
the **service account** to act as, and optionally the **LangSmith version**.
Everything else is discovered from inside the cluster: the LangSmith namespace,
version, URL, settings, the datastores it runs or connects to, and its buckets.
If the cluster doesn't show a resource, the dashboard doesn't know it exists:
it never lists a project's databases or buckets to guess.

Every panel fetches and fails on its own. A missing permission shows
**no access** in that panel and the rest keep working.

GCP (GKE), AWS (EKS) and OpenShift/OKD are built. Azure has the same interface
(`cloud/base.py`) and discovery is shared, but its adapter isn't written yet.

## Install

Setting it up with a coding agent? Point it at [AGENTS.md](AGENTS.md): the
short path from install to a checked first connection, and the rules it
follows on the way (it never handles your API key).


Needs Python 3.11 or later, and the cloud's own CLI signed in: `gcloud` for
GKE, `aws` (a profile, e.g. `aws sso login --profile NAME`) for EKS, `oc` (or a
kubeconfig) for OpenShift. smithtop only reads; see
[Minimum access](#minimum-access) for the roles it needs.

From this folder (`utils/smithtop` in a checkout of this repository, or an
unzipped `smithtop-VERSION`), install it into a venv of its own and put the
command on your PATH:

```bash
python3 -m venv ~/.smithtop
~/.smithtop/bin/pip install .
mkdir -p ~/.local/bin && ln -sf ~/.smithtop/bin/smithtop ~/.local/bin/smithtop
```

If `~/.local/bin` isn't on your PATH, add it to your shell's startup file
(`export PATH="$HOME/.local/bin:$PATH"`), or run `~/.smithtop/bin/smithtop`.
With [pipx](https://pipx.pypa.io), `pipx install .` does all three steps; with
[uv](https://docs.astral.sh/uv/), `uv tool install .`. To update, run the
install line again from the new version's folder.

On GKE, sign in as the identity that impersonates the reader service account:

```bash
gcloud auth application-default login
```

Then add your first connection with `smithtop config`.

To work on smithtop itself, with [uv](https://docs.astral.sh/uv/) 0.13.4 or
later (code changes apply on the next run):

```bash
make setup     # once: smithtop and its dev tools in .venv
make check     # what CI runs: ruff and the offline tests
uv run smithtop
```

Without make or uv: `python3 -m venv .venv && .venv/bin/pip install -e '.[test]'`,
then `.venv/bin/python -m pytest -q`.

## The three commands

These are the ones to use:

```bash
smithtop config   # start here: add, check and edit connections, set API keys
smithtop          # the dashboard of the active connection
smithtop fleet    # every connection on one page
```

### smithtop config

A full-screen menu of the connections and everything you do with them:
adding one, checking what it can reach, editing its settings and API key,
and opening its dashboard or the fleet view.

```
 smithtop config  2 connections in ~/.config/smithtop

 ❯ ● prod                           gcp        x.x.x.x       →
   ● okd                            openshift  api.okd.example.internal:6443       can't reach it (opens its tunnel)  →

     Open the fleet view            every connection on one page
     Add a connection…
     Go to the connections folder   a shell in ~/.config/smithtop; exit comes back
     Quit
```

Enter (or →) on a connection opens its actions:

- Open the dashboard
- Check what it can reach
- Show its settings (the key shows as `set (lsv2_pt_…)`)
- Edit settings…: each setting, then **API key**, which says where the key comes
  from now and opens its own choice (below)
- Make it the active connection
- Remove… (asks first)

**Go to the connections folder** starts your shell (`$SHELL`) in the
folder, so you can edit the `NAME.env` files by hand. A program can't change
your own shell's folder, so it's a new shell: type `exit` to come back. The
menu then reads the folder again, so new or changed files show up. In fact
the menu reads the folder again every time it comes back, so a file you
edit in another window is never overwritten with what smithtop read before.

Dashboards and the fleet view opened from the menu come back to it on `q`;
Ctrl-C quits. A connection's dot says whether it works, checked in the
background each time the menu shows: green when the checks a dashboard runs
first pass and its API server answers, red when they don't (or a panel failed
in its last dashboard), with the reason next to it; gray while checking. These
checks never open a tunnel and never read a key. The selected row is
underlined. Questions (add, edit, the key) and reports (check) run
on the normal screen, then wait for Enter before the menu comes back; Ctrl-C
during one cancels that step only. ↑/↓ (or k/j, or a digit) move, Esc or ←
goes back, `q` quits.

**The API key** is one item in Edit settings (and one question in `add`).
It explains, then asks, where this install's key comes from. Whatever you pick
replaces the others, so a connection never has two competing sources:

| Choice | In `NAME.env` | When to use it |
| --- | --- | --- |
| Keep it as it is | unchanged | shown first when there's already a source |
| In the connection's file | `LANGSMITH_API_KEY=lsv2_...`, typed unseen | the simplest; the file is readable by you only. Blank keeps a saved key |
| From a command | `LANGSMITH_API_KEY_CMD=op read op://vault/okd/key` | a password manager or vault; run each time smithtop starts, and nothing secret is saved |
| From an environment variable | `LANGSMITH_API_KEY_ENV=OKD_KEY` | you `export OKD_KEY=...` before running smithtop; the file only names the variable |
| No key | none | the cluster panels work; the LangSmith panels say a key is missing |

`config` needs a terminal. Scripts (and coding agents, see
[AGENTS.md](AGENTS.md)) can do the same without one: see "For scripts" under
Connections.

### smithtop fleet

Every connection in the folder on one page, one card each, in as many
columns as fit:

```
 smithtop fleet  2 shown · 1 hidden  10:12:03   every  10s   LangSmith  24h  T
┏━ ● prod  gcp · x.x.x.x ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━┓ ╭─ ● okd  openshift · api.okd… ──────────────────────╮
┃ LIVE  now · ▁▃▆ trends over the last 1h ──────────── ┃ │ can't reach the cluster: api.okd… doesn't resolve │
┃ usage   cpu 9% of 24 · mem 35% of 87G                ┃ │ if the cluster is private, open your tunnel first │
┃ nodes   3/3 ready · 24 cpu · 87G                     ┃ ╰─────────────────────────── not running · Enter ─╯
┃ pods    39 · 0 failing · 2 restarts                  ┃
┃ stores  11 ok                                        ┃
┃ events  4 warnings · kept ~1h                        ┃
┃ LANGSMITH ● up 157ms v0.18.2026121400  this key's    ┃
┃ runs          12.0/min                   ▂▃▅▄▆▅▇    ┃
┃ failing       0.2/min                    ▁▁▂▁▁▁▁    ┃
┃ projects      2 of 10 sending · busiest chat 9.0/min ┃
┃ limits        within limits                          ┃
┃ LAST 24h  LangSmith runs · T to change ───────────── ┃
┃ runs          17.3k                                  ┃
┃ errors        1.6% of runs · 277                     ┃
┃ latency       p50 1.1s · p99 8.2s                    ┃
┃ tokens        31.5M · $52.10                         ┃
┃ latest error  2m ago chat/agent: ValueError: bad too ┃
┗━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━ updated 3s ago ━┛
```

Each card has the cluster's CPU and memory in use (as a share of what its
ready nodes can give) and the glance page's status rows, then a LANGSMITH
part: up or down, its version, the same rows as the glance page's LANGSMITH
block (the install's rows first with an instance admin's key, then the
key's workspace), and the latest failed run. To stay light, a card reads no
logs or per-pod metrics. (The card above is illustrative.)

| Key | Does |
| --- | --- |
| ←/→/↑/↓ | pick a card |
| Enter | open its full dashboard; `q` there comes back |
| v | pick which connections are shown, with Space; saved for next time |
| c | switch between cards and a compact view of one line per connection (offered when the cards don't fit) |
| T, then Enter | the window the cards' LAST section totals LangSmith runs over: 1h, 6h, 24h or 7d. T chooses (again, or ←/→, to step) and reads nothing; Enter applies it; Esc keeps the old one |
| u/U, r | refresh rate, refresh now |
| q, Ctrl-C | quit |

Each card's dot and border take the color of the worst thing it shows: red
when something is broken (can't be reached, LangSmith down, failing pods, a
node not ready, a datastore down, rejected ingest, a panel failing), yellow
when something is worth a look (a growing ingest queue, 5% or more of runs
failing, a recent scale-up, warning events), green otherwise. A card that
isn't green starts with a ⚠ line saying why; a rollout in progress is listed
there too, in cyan, without making the card yellow. The compact view's dots
use the same colors.

Cards fill the columns in reading order, and each column stacks its cards
directly under each other, so a short card leaves no gap below it. When they
don't all fit, the page scrolls just enough to show the selected card whole,
with a note of how many cards are above or below, and the keys line offers
`c` for the compact view. Each of its lines has the
cluster's CPU and memory, pods and how many fail, LangSmith up and its
version, runs a minute with the error rate and p99, and what needs a look: a
rollout, a recent scale-up, rejected ingest, a growing ingest queue, a
datastore down, warning events. The version and cloud are dropped on narrow
screens.

The connections `v` hides are saved in the folder's `fleet-hidden` file.

To try the view without several clusters, `smithtop fleet --test` adds six
made-up ones (named `test-…`) next to your own: an admin key, a workspace
key, no key, a Helm rollout, crashing pods with a growing ingest queue,
rejected ingest after a scale-up, and a cluster that can't be reached. Their
numbers are invented and move a little each refresh. They touch nothing, and
hiding one with `v` lasts only until you quit.
Connections added later are shown until you hide them, and a hidden one isn't
connected to at all. Each connection runs with its own key and settings, as
with `--all` (see "Several connections at once").

## Connections

Save each install once with `smithtop config` (**Add a connection…**), then
run `smithtop` or `smithtop fleet` from anywhere. To change one later, pick
it in `smithtop config` and choose **Edit settings…**.

**For scripts.** Everything the menu does is also a command, for scripts and
agents rather than everyday use:

```bash
smithtop add          # asks for each setting in turn
smithtop ls           # ● marks the active one
smithtop use prod     # switch the active connection
smithtop show [NAME]  # one connection's settings; a key shows as "set (lsv2_pt_…)"
smithtop edit         # change settings of the active connection, picked from a list
smithtop edit prod CA_BUNDLE=~/ca.pem REDIS=   # or set them directly; empty clears
smithtop add prod     # answer every question again, starting from prod's settings
smithtop rm prod      # asks first; -y to skip
```

### Where connections live

Each connection is one file, `NAME.env`, of `KEY=VALUE` lines:

```bash
# ~/.config/smithtop/prod.env
CLOUD=gcp
CLUSTER_ENDPOINT=x.x.x.x
SERVICE_ACCOUNT=dash-reader@my-project.iam.gserviceaccount.com
CA_BUNDLE=ca.pem                  # relative paths are relative to this file
POSTGRES=x.x.x.x
TUNNEL="make -C ~/infra tunnel"   # run when the cluster doesn't answer (see Run)
LANGSMITH_API_KEY=lsv2_pt_...     # this install's key
```

The other settings are `KUBECONFIG`, `LANGSMITH_VERSION`, `REDIS`,
`SMITHDB_POSTGRES` and `REFRESH_SECONDS`. Instead of `LANGSMITH_API_KEY`, a
file can name `LANGSMITH_API_KEY_CMD` (a command that prints the key, such as
`op read op://vault/prod/key`, run each time smithtop starts) or
`LANGSMITH_API_KEY_ENV` (the environment variable that holds it).

A file counts as a connection only when it sets `CLOUD` and
`CLUSTER_ENDPOINT`. `ls` lists any other `.env` files as skipped. Unknown
lines are kept when `edit` rewrites a file, and `show` lists them as
ignored. The files are read as data: nothing goes into the environment.

smithtop uses one folder of these files, the first of:

1. `--dir PATH`. The folder must be named `.smithtop`, be the root folder,
   or contain an empty `.smithtop-dir` file, so a project folder full of other
   `.env` files is never read by mistake.
2. The nearest `.smithtop/` folder at or above the working directory, so a
   project can keep its own connections (`smithtop --dir .smithtop add`
   creates one).
3. The root folder, `~/.config/smithtop/` (`$SMITHTOP_HOME` or
   `$XDG_CONFIG_HOME` move it).

The active connection's name is in that folder's `active` file. `ls` prints
which folder it read.

**Keys in files.** `add` and `edit` write files readable by you only (`600`)
in a folder only you can open (`700`). In a `.smithtop/` folder they also
write a `.gitignore` that ignores everything. smithtop won't use a key from a
file that others can read, or from one in a git work tree that git doesn't
ignore. It says why and how to fix it, as ssh does for its keys. `add` reads
a pasted key without echoing it. `edit` won't take a key on the command
line, because shell history keeps it.

An old `connections.toml` is moved to one file per connection the first time
smithtop runs, and kept as `connections.toml.bak`.

Before `add` asks anything, it lists what this shell needs and marks each item
✓ or ✗. It checks only files and variables, with no network calls:

- **For GKE: Google credentials.** A key file named by
  `GOOGLE_APPLICATION_CREDENTIALS`, or a login with
  `gcloud auth application-default login`.
- **For EKS: AWS credentials.** An AWS CLI config or credentials file
  (`~/.aws/config`, e.g. from `aws configure sso`), or keys in the environment.
- **For OpenShift: a kubeconfig** in `$KUBECONFIG` or `~/.kube/config`. You can
  also type its path when `add` asks.
- **A tunnel or VPN**, if the cluster is private.

Fix a gap first with Ctrl-C. Nothing is saved until the end. If you pick a
cloud whose credentials are missing, `add` stops there and asks whether to go
on. Without credentials it can't look in the cluster for the URL, CA or
datastores.

Adding a connection (in `smithtop config`, or `smithtop add`) asks for:

| Setting | Blank means |
| --- | --- |
| name | (required) |
| cloud: picked from a list (`gcp`, `openshift`, `aws`) with ↑/↓ and Enter | `gcp` |
| cluster control-plane IP or DNS name (OpenShift: the API server, `host:port`; EKS: the API server endpoint, `….eks.amazonaws.com`) | (required) |
| GCP: service account to act as | your own credentials |
| EKS: AWS profile, or an IAM role ARN to assume (saved as `SERVICE_ACCOUNT`) | the default AWS credentials (`$AWS_PROFILE`, SSO, environment) |
| OpenShift: kubeconfig with a token for the cluster | `$KUBECONFIG`, else `~/.kube/config` |
| CA bundle (PEM) that signs the install's certificate | a publicly trusted certificate |
| LangSmith version | detect it from the backend image |
| where the API key comes from: saved in the file (typed without echo), a command that prints it, or an environment variable | no key; the LangSmith panels say so |

Two more questions come up only when they're needed:

| Asked when | Question | Blank means |
| --- | --- | --- |
| the cluster doesn't answer | the command that opens a tunnel to it (e.g. `make -C ~/infra tunnel`); then it waits for you to open it and checks again, or `s` skips | no tunnel |
| discovery finds the install's URL, and its certificate isn't trusted | the CA bundle that signs it, until TLS verifies (blank keeps it; the LangSmith panels then fail) | keep it |
| the cluster keeps LangSmith's Postgres or Redis, or SmithDB's metastore, address in a Secret | where it is, picked from a list: the Services that look like it (on EKS also the RDS, Aurora and ElastiCache endpoints in the cluster's VPC), **Type an address…** (`namespace/name` of a workload or Service, or a host) for when none is right, or **Leave it not visible**. A single match is the default; with several, leaving it is | leave it not visible |

Lists use ↑/↓ (or k/j, or a digit) and Enter; Esc or Ctrl-C cancels. Without a
terminal they print numbered, and a number or the option's text answers.

Before the datastore questions, `add` runs the same prerequisite checks as the
dashboard (below) and prints any problem with its fix. Bad answers (an unknown
cloud, a CA file that isn't there or holds no certificate) are asked again;
Ctrl-C or Ctrl-D saves nothing. The first connection saved becomes active.


## Run

Before drawing anything, smithtop checks what it needs and stops with the
reason and a fix rather than a screen of errors:

| Check | Blocks the run | Fix it shows |
| --- | --- | --- |
| GCP: Application Default Credentials exist and still refresh | yes | `gcloud auth application-default login` (or install the Google Cloud CLI first, if `gcloud` isn't there) |
| EKS: AWS credentials resolve and still work (one `sts:GetCallerIdentity`) | yes | `aws sso login` (with `--profile`, if the connection names one) |
| OpenShift: the kubeconfig has a context and credentials for this API server | yes | point the connection at the right kubeconfig |
| OpenShift: the token hasn't expired (a warning in its last 3 days) | yes | a new token: rerun `examples/openshift-reader.sh` |
| the API server answers | yes | runs the connection's tunnel command, if it has one (below); else names any tunnel or VPN programs running now (sshuttle, ssh forwards, IAP tunnels, kubectl port-forward, VPN clients) |
| the CA bundle exists and holds a certificate | no | fix the path |
| the tunnel command's program is installed | no | install it |

**The tunnel command.** The tunnel is the last thing tried. When every check
above it passes but the API server doesn't answer, and the connection has a
`TUNNEL`, smithtop runs it in your shell with your terminal. That happens
whether you open the connection directly, from `config`, or from the fleet
view. Logins, `sudo` passwords and other prompts all reach you, so a command
of several steps works: `TUNNEL="gcloud auth login && sudo sshuttle -D -r
bastion 10.0.0.0/8"`, or a script or Make target that runs them. smithtop
checks the cluster every second while it runs, and carries on as soon as it
answers. It gives up, with the reason, if the command fails, if it finishes
and the cluster still doesn't answer within 20 seconds, or on Ctrl-C.

A command that puts the tunnel in the background and returns (`sshuttle -D`,
`ssh -f -N -L ...`, a VPN client's connect command) is best: the tunnel then
outlives smithtop. A command that stays in the foreground runs while smithtop
does and is stopped when it exits. Avoid one that keeps reading the keyboard,
since it would compete with smithtop's keys. Without a terminal (piped
output, cron) the command isn't run, and smithtop just shows it.

Any other failure still prints its reason and points at
`smithtop --check`; `SMITHTOP_DEBUG=1` adds the traceback.

```bash
smithtop                                    # the active connection, full screen, q to quit
smithtop -C prod                            # another saved connection, this time only
smithtop -C prod -C staging                 # several at once: [ and ] switch between them
smithtop --all [--check]                    # every connection in the folder
smithtop --check                            # what can the credentials reach?
smithtop --tab detail                       # open on the Detail tab
smithtop --once [--tab glance]              # draw once and exit
smithtop --cloud gcp --cluster x.x.x.x --sa ... --ca ca.pem   # no saved connection at all
.venv/bin/pytest                            # unit tests, mocked APIs
```

Flags beat the connection, so `smithtop --sa other@...` tries another service
account against the active connection. Passing `--cluster` or `--config` skips
the active connection, so its settings don't leak into a different cluster.

### Several connections at once

With more than one `-C`, or `--all`, each connection runs on its own: its own
credentials, key, panels and refresh schedule. The header lists them all. The
one shown is lit, and each of the others has a dot: green when its panels
answer, red when one it relies on fails or it couldn't start, gray before the
first answer. `[` and `]` switch connections; tabs, sort, range and refresh
rate stay as they are. The one shown refreshes at the rate in the tab bar and
the others 3× slower. Switching brings the new one up to date within half a
refresh.

A connection that can't start (no credentials, the cluster unreachable, a key
in an unsafe file) shows why and how to fix it on its own page. The others
keep running. `--check` checks each in turn and exits with the worst result.

While several run, nothing is shared between them. The `SMITHTOP_*`
variables, the shared `LANGSMITH_API_KEY` and the setting flags (`--sa`,
`--ca`, ...) are ignored, so one install's key or settings never reach
another. Keep each key in its own file (or name a variable just for it with
`LANGSMITH_API_KEY_ENV`). With one connection, an exported `LANGSMITH_API_KEY`
still works when the file has no key.

`--check` exits 0 when no panel is **no access** or **error**, else 1. Panels
that are **unavailable** or **not configured** don't fail it. Bad inputs exit 2.

From the environment:

- `LANGSMITH_API_KEY`: a workspace **Viewer** key, used when the connection's
  file has no key of its own and only one connection runs. It turns on the
  projects, runs per minute, errors, slowest runs, feedback, workspace and
  usage-limit panels. A key, wherever it comes from, is never printed, and is
  never sent over a connection whose certificate could not be verified.
- `SMITHTOP_CA_BUNDLE`: the install's CA, when it isn't in the connection.
  With no CA for a private certificate, the unauthenticated health check
  still runs over unverified TLS and says so, and the key is never sent.

Inputs can also be set as `SMITHTOP_CLOUD`, `SMITHTOP_CLUSTER_ENDPOINT`,
`SMITHTOP_SERVICE_ACCOUNT`, `SMITHTOP_CA_BUNDLE` and `SMITHTOP_LANGSMITH_VERSION`, or in a
`smithtop.toml` (see `config.example.toml`). From lowest to highest priority:
the file, the connection, the environment, then flags.

## How it finds things (GCP)

1. **Project**: from the service account email (`name@PROJECT.iam.gserviceaccount.com`).
   With no service account, your ADC credentials and their default project are used.
2. **Cluster**: `clusters.list` in that project, matching the endpoint against each
   cluster's public, private and DNS endpoints. That also gives the cluster's CA,
   so no kubeconfig is needed; the Kubernetes API takes the same Google token.
3. **Install**: namespaces running the `langsmith-backend` image; version from its
   image tag; URL, settings and bucket names from the backend's and SmithDB's
   plain environment and ConfigMaps.
4. **Datastores**: Postgres, Redis and ClickHouse workloads running in those
   namespaces; a Cloud SQL Auth Proxy sidecar's instance; and any datastore host
   that appears in plain config. An outside host IP is matched to a Cloud SQL or
   Memorystore instance in the project.

Secrets are never read. LangSmith usually keeps its Postgres and Redis
connection strings in Secrets, so for most installs smithtop can't see where
they are. Name them in the connection (adding it in `smithtop config` asks, and
**Edit settings…** changes them; in scripts,
`smithtop edit NAME postgres=… redis=… smithdb_postgres=…`; or `--postgres`,
`--redis`, `--smithdb-postgres`):

| You give | smithtop shows |
| --- | --- |
| `namespace/name` of a StatefulSet, Deployment or Service with a selector, in any namespace | its pods' readiness, CPU, memory and disk, as for the install's own pods |
| `namespace/name` of a Service with no selector | the address it forwards to, as an outside host |
| an outside host or IP | on GCP, the matching Cloud SQL or Memorystore instance's metrics (? "no access, needs roles/cloudsql.viewer" or `roles/redis.viewer` without them); elsewhere "no metrics" (◇): located, but nothing to measure it with |

Until then such a datastore shows as **not visible**, with the Secret's name
and the Services that look like it (port 5432 or 6379, or a postgres, redis or
valkey name, outside the platform's own namespaces), labeled "probably …?":
any app's database matches, so it is a guess.

## Amazon EKS

| What | From |
| --- | --- |
| the cluster | `eks:DescribeCluster` (its endpoint, region, CA and VPC); the region comes from the endpoint's name |
| pods, workloads, events, rollouts, install discovery | the Kubernetes API, with a token made as `aws eks get-token` makes it (a presigned `sts:GetCallerIdentity`), so no kubeconfig or `aws` CLI is needed at run time |
| CPU and memory charts, sparklines | metrics-server (`metrics.k8s.io`), sampled every 10 s. It reports only the present, so the charts fill in from when smithtop started, and network columns stay empty |
| volume use (in-cluster datastores) | the kubelet's stats summary, through `nodes/proxy` |
| what each pod is doing | pod logs from the Kubernetes API, as on OpenShift |
| log lines a minute | not available without Container Insights or a log store; the LOGS chart counts the pod logs read |
| Postgres and Redis | RDS and Aurora (`AWS/RDS`: connections, CPU, free memory, disk used) and ElastiCache (`AWS/ElastiCache`: connections, engine CPU, memory used), matched by host name |
| buckets | `AWS/S3` size and object count, which S3 reports once a day: a new bucket shows **not yet** for its first day. Request counts need request metrics turned on per bucket, so they're not shown |

**Credentials.** boto3's usual chain: the connection's `SERVICE_ACCOUNT` is an
AWS profile name, or an IAM role ARN to assume; blank uses `$AWS_PROFILE`, SSO,
environment keys or an instance role. An expired SSO login shows as **not
configured** with the `aws sso login` fix.

**Datastores.** The LangSmith chart keeps Postgres and Redis addresses in
Secrets, so they show as not visible until the connection names them
(`POSTGRES=`, `REDIS=`, `SMITHDB_POSTGRES=` set to the RDS or ElastiCache
endpoint). Adding the connection in `smithtop config` offers the ones in the
cluster's VPC.

**Minimum access:**

| Permission | Used for |
| --- | --- |
| `eks:ListClusters`, `eks:DescribeCluster` | finding the cluster whose endpoint the connection gives |
| an EKS access entry with `AmazonEKSViewPolicy`, cluster-wide | the Kubernetes reads, metrics-server and pod logs |
| `nodes/proxy` get (a ClusterRole of its own; the view policy hasn't it) | optional: volume use of in-cluster datastores |
| `cloudwatch:GetMetricData` | RDS, ElastiCache and S3 metrics |
| `rds:DescribeDBInstances`, `rds:DescribeDBClusters`, `rds:DescribeDBSubnetGroups` | matching a Postgres host to its instance, and listing candidates in `add` |
| `elasticache:DescribeReplicationGroups`, `elasticache:DescribeCacheClusters`, `elasticache:DescribeCacheSubnetGroups` | the same for Redis |
| `sts:AssumeRole` on the role | only when the connection names a role ARN |

## OpenShift and OKD

OpenShift has no cloud API in front of it, so smithtop reads everything from
the cluster itself:

| What | From |
| --- | --- |
| pods, workloads, events, rollouts, install discovery | the Kubernetes API, with a kubeconfig |
| CPU, memory and network charts, sparklines, volume use | the cluster's Prometheus, through the `thanos-querier` route in `openshift-monitoring` |
| what each pod is doing | pod logs from the Kubernetes API, a few hundred lines per container per read |
| log lines a minute | not available: OpenShift keeps no counts without a log store, so the LOGS chart counts the pod logs read since smithtop started |
| managed datastores, bucket metrics | not available: there is no cloud API to match them with |

**Credentials.** smithtop uses the kubeconfig context whose cluster server
matches the connection's API server, so one kubeconfig can hold many
clusters. It needs a bearer token, because Prometheus accepts nothing else;
the installer's client-certificate kubeconfig can read the cluster but gets
**no access** on every chart. Login plugins (`exec`) aren't run.

**Minimum access:** the `cluster-reader` and `cluster-monitoring-view` cluster
roles. `examples/openshift-reader.sh`, run once as a cluster admin, creates a
service account with exactly those (named by `NAME`, labeled with `LABEL`), and
writes a kubeconfig with its token:

```bash
KUBECONFIG=ADMIN_KUBECONFIG NAME=smithtop-reader examples/openshift-reader.sh ~/.kube/smithtop-okd 720h
smithtop config       # Add a connection…: cloud openshift, API server api.CLUSTER.DOMAIN:6443, that kubeconfig
```

**CA bundle.** The connection's CA bundle is used for both the LangSmith URL and
the Prometheus route, since both are served by the cluster's apps ingress:
give it the ingress CA. The API server's CA comes from the kubeconfig.

**A private cluster** (an internal API, as an OKD install with `publish: Internal`
has) must be reachable from where smithtop runs, e.g. through a bastion tunnel.

## Minimum access

GCP roles for the service account:

| Role | Used for |
| --- | --- |
| `roles/container.viewer` | finding the cluster, and reading pods, Deployments, StatefulSets, their ReplicaSets and ControllerRevisions (to date rollouts), HorizontalPodAutoscalers, ConfigMaps, Services and EndpointSlices (to find datastores) and events |
| `roles/monitoring.viewer` | cluster, node and pod CPU, memory and network, log lines a minute, volume usage, and Cloud SQL, Memorystore and GCS metrics |
| `roles/cloudsql.viewer` | optional: match a Postgres host IP to its Cloud SQL instance |
| `roles/redis.viewer` | optional: match a Redis host IP to its Memorystore instance |
| `roles/logging.viewer` | optional: what each pod is doing, from its container logs. It reads every log in the project; without it, "doing" falls back to CPU and network |

Your own identity needs `roles/iam.serviceAccountTokenCreator` on that service account.

### Creating the service account

`terraform/gcp` creates it with the roles above, and lets the identities you
list impersonate it:

```bash
cd terraform/gcp
cp terraform.tfvars.example terraform.tfvars   # set project and impersonators
terraform init && terraform apply
```

Pass the `service_account` output as `--sa`. Set `match_managed_datastores = true`
to add `roles/cloudsql.viewer` and `roles/redis.viewer`. New impersonation grants
can take a minute or two to work.

`roles/container.viewer` can't read Secrets, and has no permission for the
`metrics.k8s.io` API behind `kubectl top`; no predefined GKE role does. So pod
CPU and memory come from Cloud Monitoring:
`kubernetes.io/container/cpu/core_usage_time` as a rate, and
`kubernetes.io/container/memory/used_bytes` (non-evictable).

LangSmith (optional key): a workspace **Viewer** has every permission the
panels use:

| Panel | Endpoint | Permission |
| --- | --- | --- |
| Health and version | `GET /api/v1/ok`, `/api/v1/info` | none |
| Projects | `GET /api/v1/sessions`, `POST /api/v1/runs/stats` | `projects:read`, `runs:read` |
| Runs / minute | `POST /api/v1/runs/stats` | `runs:read` |
| Workspace activity (runs, errors, latency, tokens and cost over the window) | `POST /api/v1/runs/stats` | `runs:read` |
| Recent errors, slowest runs | `POST /api/v2/runs/query` | `runs:read` |
| Recent feedback | `GET /api/v1/feedback` | `feedback:read` |
| Workspace objects | `GET /api/v1/workspaces/current/stats` | `workspaces:read` |
| Usage limits | `GET /api/v1/workspaces/current/usage_limits` | `workspaces:read` |
| Instance health | `GET /api/v1/platform/ops/instance-admin/health` | an **instance admin's** key: `organization:installation-operations:manage`, and an email listed as an instance admin |

Instance health is the one panel a Viewer key can't read. Neither key is the
lesser setup: a workspace key fills the LANGSMITH block from its own projects
(below), and an admin's key adds the install-wide rows above them. Without an
admin's key, only `--check` and the Detail tab mention the instance health
panel. It's a GET and changes nothing, but the key it needs could, so keep
that key to yourself.

`runs/stats` is always asked with the projects named: Runs / minute asks once
per project, and Workspace activity asks once for all of them. An install too
old for one of activity's figures gets asked again without picking figures.
Runs are queried with the v2 `runs/query`, which works on installs without
ClickHouse.

## The glance page

Everything on one screen, like glances, with no space left empty. When a
section has more than fits, it scrolls on its own instead of pushing the rest
off screen.

- **The header** shows how long ago each main feed was fetched (pods, metrics,
  logs, cluster, LangSmith): green on schedule, yellow overdue or failing, red
  well overdue.
- **A sidebar on the left** (64 columns; more columns of it when there is
  room), in this order:
  - status: nodes, pods failing and restarts, rollouts, LangSmith
    up/latency/version (with ingest requests a second and the ingest queue
    when instance health is readable), runs a minute with the error rate and
    p99, a **limits** line when the workspace's ingest is being rejected, and
    metrics lag
  - a CPU and memory sparkline per node; a node that joined in the last hour
    is marked `new 6m` (its image pulls show as a burst on the network chart)
  - cluster CPU, memory and network charts, with requests (cyan ╌) and limits
    (magenta ╌) marked and used/requested/limit in the title
  - log lines a minute, with errors in red
  - LangSmith runs, datastores, buckets, workload readiness
- **Pods** take the rest of the width, one line each:
  - state
  - CPU and memory sparklines
  - CPU and memory bars, each followed by used, requested and limit
  - network in and out, restarts, age
  - **what it is doing**

  Names are shown whole (up to 64 characters). When room is short, the
  sparklines, network and age go first, then names shorten, then the numbers.
  Pods split into two or three columns only when a column would otherwise
  have more room than it can use.

  A line under the pods shows the sort in force first (so narrow screens
  keep it), then explains the bars and units:
  - █ used: green within the request, yellow over it, red at 90% of the limit
  - ░ requested but unused
  - · room up to the limit
  - › no limit
  - CPU is in cores, with `m` for millicores (1000m = 1 core), as in
    Kubernetes. Used, requested and limit each have their own column; the
    used figure is colored like its bar
  - memory is in K/M/G of 1024ⁿ bytes
- **Under the pods**, when there is room:
  - warning events
  - run errors
  - **LANGSMITH**: LangSmith's health as the key sees it. When the pods
    fill the screen, it moves into the sidebar after the charts.

**LangSmith health.** The block works with any key. Its title says what it
covers: `this key's workspace (N projects)`, or `whole install + this key's
workspace` with an instance admin's key, which shows the install's rows first.

The block has two parts, each under its own heading, and a value is never
mixed with the other kind on one line: **LIVE** (the install's rows, then
the workspace's live rows; each value is now, and the sparkline beside it
is how it got there over the window, as the heading says) and **LAST 1h** (or whatever the page's window
is: the workspace's totals). Any workspace key (a Viewer's is enough) gives
the root runs of the projects it shows (up to `max_projects`):

| Part | Row | Shows | Marked when |
| --- | --- | --- | --- |
| LIVE | runs | root runs a minute, now | |
| LIVE | failing | failed runs a minute, now | any failing |
| LIVE | projects | how many are sending runs now, and the busiest | |
| LIVE | limits | whether the workspace is within its usage limits | ingest is being rejected |
| LAST | runs | root runs in the window | |
| LAST | errors | share of those runs that failed, and how many | ≥ 5% of runs |
| LAST | latency | p50 and p99 of those runs, and p50 time to first token | p99 ≥ 30s |
| LAST | tokens | tokens and cost in the window | |

The runs and errors rows' trends are counted by smithtop from when it
started, so they fill in as it runs.

An instance admin's key adds the install's own series. Self-hosted LangSmith
records its services every minute and shows them in Settings > Instance.
smithtop reads the same series, so they count every request and job across
the whole install, not a sample of log lines:

| Row | Shows | Marked when |
| --- | --- | --- |
| ingest | run ingest requests (`POST /runs`, `/runs/batch`, `/runs/multipart`, `PATCH /runs/{id}`) a second, p50 and p99 | p99 ≥ 5s |
| trace reads | `GET /traces/{id}/runs` and `POST /traces/prefetch` a second (or a minute), p50 and p99 | p99 ≥ 5s |
| ingest queue | runs waiting to be written | it grew by half (and 100+) in 10 minutes |
| smithdb | requests a second across every SmithDB component, worst error rate and p99, pods up | errors ≥ 1%, a pod down |
| ingest / queries / compaction | SmithDB batches and pending entries; queries waiting and refused; compaction jobs queued, the oldest, failures, worker use | a query waiting or refused, a job older than 10m or failing, workers ≥ 90% busy |
| postgres | share of connections in use, database size | ≥ 80% of connections |
| redis | memory as a share of maxmemory, commands a second, evictions, refused connections | ≥ 80% memory, any eviction or refusal |

Each install row ends with its trend over the hour, in one column. A row an install
doesn't report (no SmithDB, Redis without maxmemory) is left out. Needs
LangSmith from mid-November 2026 on. The Detail tab lists every series with
its latest value.

**Rollouts.** A `helm upgrade` that changes resources, images or config
replaces pods across the install. For a few minutes, old pods are killed, new
ones are pending, pulling images or failing startup probes, and some wait for
a node, which can look like everything crashing. smithtop shows it as a
rollout instead:
- a **rollout** line in the status, e.g. `helm langsmith 0.18.28 · 9/17
  updated · 2m ago` while it runs, then `17 workloads done · 11m ago`. The
  release and chart come from the labels Helm writes on each workload, and
  the time from when each workload's current ReplicaSet (or StatefulSet
  revision) was created. The chart named is the one deployed now: a
  values-only upgrade, like a resize, doesn't change it. Helm's own release
  history lives in Secrets, which smithtop never reads.
- a magenta `┊` on every chart where each rollout in the range began, so a
  jump in CPU, network (image pulls) or log lines can be matched to it
- pods of a rolling workload marked `↻` (the old revision, being replaced)
  or a cyan `◐` (the new revision, starting, with the reason, such as
  `ContainerCreating`). They're counted as "in rollout", not "failing", and
  warning events from the minutes after a rollout began are counted apart.
- rolling workloads in the sidebar and on the Detail tab, with how many are
  updated and the chart each release is on

**Starting pods and autoscaling.** A pod on its way up isn't failing. One that
is less than 3 minutes old, not ready yet, with no error (only
`ContainerCreating` or `PodInitializing`) and no restarts is **starting**: a
cyan `◐` (or `◌` while pending), counted as "N starting" in the status. A
crash, an image-pull error or a restart makes it failing however young it is,
and so does taking longer than 3 minutes.

Most new pods outside a rollout come from a HorizontalPodAutoscaler adding
replicas. smithtop reads each autoscaler's `SuccessfulRescale` events
(Kubernetes keeps events about an hour), with the Deployment's own event for
the size it scaled from, and shows:
- a **scaled** line in the status for the last 30 minutes, e.g.
  `platform-backend 1→2 · cpu above target · 6m ago`
- a yellow `┊` on every chart where it happened (rollouts stay magenta)
- the workload in the sidebar as `⇡ name 1/2 scaling up` rather than short of
  replicas
- on the Detail tab, the recent changes, and every autoscaler with its range,
  its metrics against their targets, and **at max** when it can't add more

**The window.** The page has one window, shown in the tab bar: 1h, 30m, 15m
or 5m. `t` steps to the next shorter one and `T` goes back. It sets how far
back every chart and sparkline reaches, and what the LANGSMITH block's LAST
part and the run errors total over. The charts' feeds always hold the full
hour, so they change at once; LangSmith's totals are read again within a
second or two (the old ones say which window they cover until then).

**Live or over the window.** Nearly everything on the page is live. The
charts are live values kept over the window, not averages of it:

| What | Is |
| --- | --- |
| pod and node CPU and memory | live: metrics-server or Cloud Monitoring, each a sample over about the last minute |
| pod status, ready nodes, rollouts, autoscalers | live: what the API server says now |
| restarts | counted since each pod started |
| datastores (Postgres, Redis, buckets) | live: the cloud's latest point, 1 to 5 minutes; bucket sizes are reported once a day |
| LangSmith up/down and response time | live: one request each refresh |
| install rows (ingest, queue, SmithDB, Postgres, Redis) | live: the latest minute's snapshot; the trend is the last hour |
| runs and failing a minute, projects sending, limits | live |
| runs, errors, latency, tokens under LAST | totals over the window |
| run errors | the failed runs in the window |
| warning events | what Kubernetes still keeps, about the last hour, whatever the window |

**Wider windows (fleet view).** The fleet's cards can total LangSmith runs
over 1h, 6h, 24h or 7d (`T`, then Enter). A wide window is a big query, so
choosing reads nothing until Enter, and wider windows are read less often:
every 2 minutes at 6h, 5 at 24h, 15 at 7d. A card's LIVE part doesn't
change with it. Opening a card's dashboard puts the dashboard's own window
on that connection; going back puts the fleet's back.

**How the charts move.** Each column is a fixed slice of clock time (range ÷
columns). It holds the mean of the samples in that slice, or the current
sample when the slice is shorter than a sample. A column's value never changes
once its time has passed, so the picture steps left one column at a time.
When parts of a total are sampled a second apart (node network in and out,
replicas), they are matched by minute before adding. A part that hasn't
reported yet reads as "not yet", not as a dip. Data-scaled axes (network,
logs) round up to round numbers, so they rescale only when the data crosses
one.

**Sorting.** The default order puts problems first, then sorts by name. You
can sort by any column with these keys:
- `s` cycles through: auto, cpu, mem, net, restarts, age, name
- `S` reverses the order
- `c`, `m`, `n`, `a` jump to cpu, memory, name, auto; pressing the same key
  again reverses

The sorted column's header is highlighted with ▼ or ▲. The keys are listed
on the tab bar, which fits a 130-column screen.

**"Doing"** comes from each pod's last minute of logs, interpreted rather than
printed:
- requests are grouped by route, with a rate (`POST /api/v1/runs/multipart
  12/m`)
- queue jobs are grouped by function
- otherwise it shows the latest message
- errors are in red

Probes and metric scrapes count as idle. Only named fields are read, so
headers and payloads in structured logs never reach the screen. Without log
access it says idle or busy from CPU and network.

**The log chart** uses Cloud Monitoring's own count of log entries
(`logging.googleapis.com/log_entry_count`, `roles/monitoring.viewer`). That
covers the whole hour in one cheap read; reading an hour of raw entries on a
busy install would mean hundreds of thousands of them. These counts include
probes. "Errors" means entries logged at ERROR severity or worse; they're
drawn in red over the area. Without that
metric, the chart falls back to the counts interpreted from the log feed,
starting from when the dashboard started.

**When space runs short**, it gives way in this order:
1. charts shrink (to 4 lines of plot)
2. buckets and workloads drop
3. healthy replicas of a workload fold into one line (`backend ×3`, with
   totals)
4. the feed under the pods goes
5. only then are pods left out, counted on the last line

Below 185 columns the sidebar becomes a band across the top. Names shorten,
and the sparklines and exact numbers go before the bars do.

**Refresh rate:** the tab bar shows it ("every 10s"). `u` steps slower
(2s → 5s → 10s → 30s → 1m → paused) and `U` faster; `r` refreshes now, paused
or not. Each feed scales with the rate. At the default 10s:
- pods, logs and LangSmith health: every 10s
- metrics and log counts: every 30s
- everything else: every 10s

So at 2s, metrics refresh every 6s; at 1m, every 3 minutes. While paused,
the header's ages turn gray instead of red. The dashboard starts at `-i
SECONDS`, else the connection's refresh setting (**Edit settings…** in
`smithtop config`), else 10s. Faster rates mean more calls to the Kubernetes
API and the cloud's monitoring API.

**Keys:** ←/→ (or 1–2) switch tabs, `u`/`U` change the refresh rate, `r`
refreshes now, `q` quits. On a narrow terminal the tab bar shortens its hints
so every key stays visible.

**Scrolling sections (Glance).** The pod list, warning events, run errors,
LangSmith health and any sidebar block can each have more lines than fit.
When the pods and the blocks under them don't both fit, those blocks keep up
to 40% of the height, so pods and warnings can't push them off screen, and the
pod list becomes a window (`pods 1–21 of 60`). A heading shows what's hidden
(`↑10 ↓9`).

| Key | Does |
| --- | --- |
| Tab / Shift-Tab | move between the sections that overflow; the one with focus has an inverted heading |
| ↑ ↓ or `k` `j` | scroll it a line |
| PgUp PgDn, Space | scroll it a page |
| Home End, or `g` `G` | jump to the top or bottom |

Each section keeps its place across refreshes. Tab switches tabs on the
Detail tab, where nothing scrolls.

1. **Glance**
2. **Detail**: everything the glance page doesn't show, in this order:
   - LangSmith projects: projects with runs get a row each; idle ones share one
     line
   - recent feedback
   - slowest runs
   - workspace objects, as one line of counts
   - usage limits
   - the discovered install
   - workloads: those short of their replicas get a row each; the fully ready
     ones share a list
   - autoscaling: recent replica changes, then each autoscaler's replicas,
     range (yellow "at max" when full) and metrics against their targets

   Each panel is a heading and its content, with no fixed boxes, so a quiet
   install takes little room. Panels pack into one to three columns depending
   on the width, each going into the shortest column. Tables keep their
   natural width, so numbers sit next to their names. If a column is too tall,
   its tallest panels are cut down evenly, each ending with "… N more lines".

## Panels

- **Cluster CPU & memory** (GKE metrics, `roles/monitoring.viewer`):
  `kubernetes.io/container/cpu/core_usage_time`, `cpu/request_cores`,
  `cpu/limit_cores`, `memory/used_bytes` (non-evictable), `memory/request_bytes`,
  `memory/limit_bytes`; allocatable from the Kubernetes node list.
- **Pod metrics**: the same container metrics per pod over the last hour, and
  `kubernetes.io/pod/network/{received,sent}_bytes_count`. Requests and limits
  come from each pod's spec.
- **Pod activity**: Cloud Logging `entries.list` for the install's namespaces,
  read incrementally (`roles/logging.viewer`, optional). It fills each pod's
  "doing" column; a busy install logs more than a refresh reads, so these are
  a sample, not counts.
- **Instance health**: LangSmith's own per-minute series (see "LangSmith
  health"), for the whole install.
- **Log lines / minute**: `logging.googleapis.com/log_entry_count` for the
  install's namespaces over the last hour, by severity (`roles/monitoring.viewer`).
- **Discovered install**: cluster, namespaces, version and where it came from,
  URL, key settings (ClickHouse/SmithDB, blob engine), datastores and buckets.
- **LangSmith health**: `/ok` latency, API version (flagged if it differs from
  the cluster's images), license expiry, TLS state.
- **Projects, runs / minute, recent errors, slowest runs, feedback (newest
  across every project; the list endpoint needs a project filter), workspace
  objects, usage limits**: with an API key. "Slowest" is the slowest of the
  latest 200 root runs in the window, because v2 has no latency sort. Runs per
  minute appears from the second refresh.
- **Deployments & StatefulSets**, **warning events**.
- **Datastores**: each Postgres, Redis or ClickHouse found, with where it runs:
  in-cluster (ready, CPU, memory, volume use), managed (Cloud SQL or Memorystore
  metrics), or not visible (with the reason).
- **Object storage**: each bucket the install is configured with: engine, user,
  size, requests and error rate over the last hour (GCS), or size and object
  count (S3).

## Adding Azure

Subclass `CloudAdapter` (`src/smithtop/cloud/base.py`): find the cluster
from the endpoint, give a Kubernetes GET, and read that cloud's metrics. Then
wire it into `cloud/__init__.py`. Discovery and the panels need no change.
`cloud/azure.py` lists the planned APIs, metrics and roles; `cloud/aws.py` is
the nearest example.

## Status

Read-only against live GKE, EKS and OKD installs. Not checked yet:

- EKS with a least-privilege role (only with an administrator so far);
- matching Cloud SQL through the Cloud SQL proxy, and by host IP;
- AlloyDB, which has no matching yet.
