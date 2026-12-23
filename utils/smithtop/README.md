# smithtop

> **Status:** read-only dashboard. Run against live GKE, EKS, OKD and AKS installs, and, through a kubeconfig context with the generic adapter, a bare-metal k3s install. EKS, GKE and OpenShift through a kubeconfig context are tested against fake clusters so far.

A read-only terminal dashboard for a running self-hosted LangSmith install, in the spirit of btop and k9s: pods, rollouts, events, data stores, cloud metrics and LangSmith's own run health on one screen, and a fleet page across installs. It changes nothing anywhere.

Author: Matthew Turner.

<picture>
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/glance-light.svg">
  <img alt="smithtop's Glance tab on a made-up cluster with two failing pods, the ingest queue backed up and the chart's alerts firing" src="docs/screenshots/glance-dark.svg">
</picture>

The screenshots are drawn by `make screenshots` from the made-up clusters of `smithtop fleet --test`, here a staging cluster with failing pods and a growing ingest queue, on the brand's background. In a terminal, smithtop paints no background, so your own background, font and transparency show through, and a quiet cluster draws flat lines.

## Install

Needs Python 3.11 or later and [uv](https://docs.astral.sh/uv/) 0.13.4 or later (or [pipx](https://pipx.pypa.io)). From this folder:

```bash
make install     # uv tool install --force .   (pipx install --force . when uv is missing)
smithtop --version
```

If `smithtop` is not found, put the tool directory on your PATH (`uv tool update-shell`). Run `make install` again from a newer checkout to upgrade, `make uninstall` to remove it. Setting up with a coding agent? Point it at [AGENTS.md](AGENTS.md).

## Point it at a cluster

smithtop reads the kubeconfig context `kubectl` points at: `--kubeconfig`, else `$KUBECONFIG` (a list of files is merged), else `~/.kube/config`; `--context`, else the file's current context. It never writes a kubeconfig. Logins work as `kubectl` runs them: token, token file, client certificate, or an exec plugin (`aws eks get-token`, `gke-gcloud-auth-plugin`, `kubelogin`, `oc`). The old `auth-provider` login is refused.

Each LangSmith install module keeps one kubeconfig per cluster, `~/.kube/langsmith-<cluster>`, and never touches `~/.kube/config`. Make one current in your terminal, then run smithtop:

| Where | Get the kubeconfig |
| --- | --- |
| Terraform AWS module | `source modules/aws/infra/scripts/set-kubeconfig.sh` (the GCP and Azure modules follow by v0.19) |
| EKS, by hand | `aws eks update-kubeconfig --name <cluster> --kubeconfig ~/.kube/langsmith-<cluster>` |
| GKE, by hand | `KUBECONFIG=~/.kube/langsmith-<cluster> gcloud container clusters get-credentials <cluster> --location <location>` |
| OpenShift or OKD | `examples/openshift-reader.sh` writes a read-only one (see [OpenShift](#openshift-and-okd)), or `oc login` with `KUBECONFIG` set |
| Bare metal (k3s, kubeadm) | `scp <server>:/etc/rancher/k3s/k3s.yaml ~/.kube/langsmith-<cluster>`, then set `server:` to the address you reach the API on, not `127.0.0.1` |

```bash
export KUBECONFIG=~/.kube/langsmith-<cluster>     # set-kubeconfig.sh does this for you
smithtop
```

A new terminal needs the `export` again, which keeps it plain which cluster smithtop and `kubectl` are looking at.

**Nothing to export?** When kubectl has nothing to point at (no `--kubeconfig`, no `$KUBECONFIG`, and `~/.kube/config` missing or with no current context), smithtop looks in `~/.kube` for the files the install modules write: `langsmith-*`, and `*.yaml` files that are kubeconfigs with a current context (the bare-metal repo writes `~/.kube/<cluster>.yaml`). With one it uses that file and says so (`using ~/.kube/langsmith-lab (no current context in $KUBECONFIG or ~/.kube/config)`). With several it shows a picker (file, context, server host) in a terminal, and elsewhere lists them with the `export KUBECONFIG=...` line that picks one. It never reads `~/.kube/config` this way, only lists what is beside it, and never prints a file's contents.

## Run

```bash
smithtop                     # the dashboard of the current context; q quits
smithtop --check             # fetch every panel once, print what the login can reach, exit 0 or 1
smithtop --once              # draw once as text and exit
smithtop fleet               # every saved connection on one page
smithtop config              # a full-screen menu of saved connections, their API keys, and Settings
smithtop --context other     # another context in the same kubeconfig
smithtop -C prod             # a saved connection (below)
```

The fleet page, one card per saved connection:

![smithtop fleet: six made-up installs, one card each, coloured by their worst state](docs/screenshots/fleet-dark.svg)

`--help` lists every flag. `--check` exits 0 when no panel says **no access** or **error**; **unavailable** and **not configured** do not fail it. Before drawing anything smithtop checks the login, that the API server answers and the CA bundle, and stops with the reason and a fix.

Three tabs, each a level deeper, every section a box whose border turns peach or red with its state:

1. **Glance**: everything at a glance. A verdict leads STATUS (`✖ 2 pods failing · LangSmith alert: backlog age`), then nodes, pods with requests and limits, the LangSmith vitals, warning events and run errors.
2. **Cluster**: the infrastructure and the install. The discovered install (URL, version, settings, Helm releases), nodes, deployments and statefulsets, autoscaling, data stores as Kubernetes sees them, events, and the catalog's Kubernetes signals (OOMKilled, including a container OOM-killed on its last run; pods that cannot start, including image-pull and config errors; autoscalers at max). The most restarts on one pod is shown in gray, not judged: a pod counts restarts since it started, and the catalog's levels are for 30 minutes.
3. **LangSmith**: LangSmith and SmithDB in depth, from the chart's catalog (below), and the workspace's projects, slowest runs, feedback and limits.

On a terminal of at least 120x40 the header grows into a bar with the cluster's facts, the keys and the LangSmith mark.

![smithtop's Cluster tab on a made-up cluster: the install, nodes, workloads, autoscaling and the Kubernetes signals in boxes](docs/screenshots/cluster-dark.svg)

Keys: `Left`/`Right` or `1`, `2` and `3` switch tabs (Glance, Cluster, LangSmith), `t`/`T` the time window, `Tab` then `Up`/`Down` (or `j`/`k`) scrolls a section, `u`/`U` the refresh rate, `p` turns the placeholders off and on, `r` refreshes now, `[` and `]` switch between connections, `K` adds the LangSmith API key (shown in the hints only while there is none), `q` quits.

Light or dark: smithtop matches the background it is drawn on. It asks the terminal for its background colour (most terminals answer, on macOS, Linux and Windows, and tmux answers for the terminal it runs in), so a terminal that follows the system's appearance is followed too. When the terminal doesn't say, it reads `COLORFGBG`, then the desktop's setting (macOS appearance; the freedesktop portal, GNOME or KDE on Linux; the Windows app theme), skipping the desktop over SSH, and otherwise draws dark. `SMITHTOP_THEME=light` or `dark` chooses for you, as does Colours in `smithtop config` > Settings: the brand's dark and light and 30 more schemes, in a list beside a made-up dashboard that redraws in the one under the cursor, applied at once (the menu starts itself again in the new colours). A palette chosen either way is drawn on its own background, and the whole terminal window, padding included, takes that colour (OSC 11; inside tmux it needs `allow-passthrough on`) until smithtop exits, when the terminal's own colour is put back. `auto` changes neither; `NO_COLOR=1` turns colour off.

**Settings** (`smithtop config` > Settings) are smithtop's own, the same for every connection, kept in `~/.config/smithtop/settings` (owner-only; a project's `.smithtop/` folder never sets them): Colours (`auto`, `dark`, `light`, or a scheme's id such as `theme-6`, also accepted by `SMITHTOP_THEME`) Volume use from the kubelet (`off` unless you turn it on, after a warning; see Minimum access), and Clusters without TLS checks (`off`: a kubeconfig with `insecure-skip-tls-verify` is refused until you turn it on, after a warning).

### What it adds for each platform

The adapter is detected from the cluster; `--cloud kubernetes|aws|gcp|openshift` (or `CLOUD` in a connection) overrides it.

| Detected from | Adapter | Reads |
| --- | --- | --- |
| an `*.eks.amazonaws.com` server | EKS | Kubernetes, plus CloudWatch, RDS, ElastiCache and S3 metrics |
| a `gke_` context name, `gke-gcloud-auth-plugin` or `*.gke.goog` | GKE | Kubernetes, plus Cloud Monitoring (CPU, memory, network, volumes, log counts), Cloud SQL, Memorystore and GCS |
| `route.openshift.io` served | OpenShift | Kubernetes, plus the cluster's Prometheus |
| anything else (bare metal, AKS) | generic Kubernetes | the cluster's Prometheus when it can read one (an hour of CPU, memory, network and volume history from the first frame), else metrics-server CPU and memory (history builds from the samples since smithtop started) and, only when turned on in Settings, kubelet volume use through `nodes/proxy` (see the warning under Minimum access); pod logs |

Pods, workloads, events, rollouts, install discovery and pod logs come from the Kubernetes API on every platform. A missing permission shows **no access** in that panel and the rest keep working.

### The LANGSMITH block

The block under the pods shows LangSmith's vitals: ingest, trace reads, the ingest queue, SmithDB, Postgres and Redis, each with an hour-long sparkline, its value and a colour. Where they come from, in order:

1. **The cluster's Prometheus.** smithtop finds the Service the Prometheus Operator or kube-prometheus-stack labels and reads it through the API server's `services/proxy`; nothing to configure. History is there from the first frame, and no key is needed. The heading says `(prometheus)`.
2. **An instance admin's LangSmith key.** The install's own health API, as Settings > Instance shows it. The heading says `(admin API)`.
3. Neither: one muted line says `vitals need the cluster's Prometheus or an instance admin key`. A workspace key still fills the runs, failures, projects and limits rows below it.

Neither the queries nor the levels are smithtop's. The trends are the queries of the LangSmith chart's observability dashboard, and each row's value and colour come from the chart's signals (`signals.json`: the expression, the early level and the alert level). Both files are vendored unmodified in `src/smithtop/catalog`, pinned to the commit named in `SOURCE`, and refreshed with `make catalog REF=<ref of langchain-ai/helm>`. A row turns yellow at a signal's early level and red at its alert level; when the chart's own alert for the row's signals is firing or pending (read from the rules API, groups `langsmith-*`, by the rule's `signal` label) that wins: red for a firing urgent alert, yellow for anything else, including a rule that fails to evaluate (named with "rule failing"). A quiet series doesn't hide its row's firing alert. Firing alerts are named at the block's heading and in the Glance verdict. A series Prometheus does not have shows as `no data`, never zero, except where the chart says an empty result is a healthy zero (no 5xx at all). Postgres and Redis rows need the chart's exporters (`postgres-exporter`, `redis-exporter` in `SIGNALS.md`). A Prometheus with none of LangSmith's series (on OpenShift, until user workload monitoring is on) gives way to an instance admin key's health. With placeholders on (the default), a missing Prometheus or admin key gets a muted box in the space it would fill, saying why it is missing, what it would show and how to add it; `p` hides them, leaving the layout as it is without them.

The made-up clusters of `smithtop fleet --test` name their sources (`prometheus + workspace key`, `admin key, no prometheus`, `metrics-server only, no key`) and read their numbers through the same code from canned Prometheus responses.

### The LangSmith tab

Tab 3 is the deep dive the Glance block summarises: LangSmith and SmithDB health as a grid of rounded boxes, one per catalog tab (Write path, Read path, Compaction, Stores, Agents, Egress; a tab with many rows is split by its catalog sections). Each row is a catalog signal or a dashboard panel with an hour of trend, its value in the catalog's unit and its level word (`ok`, `warn 10m`, `crit 30m`). A firing alert of the chart is named on the row it concerns (`✖ BacklogAge`, in red, with the box's border red); a pending or warning one is `▲` in yellow. Resources and Scaling are on tab 2. Below the grid are the workspace's projects, slowest runs, recent feedback, objects, usage limits and instance health, laid out to the height left; what does not fit is named in one line.

Everything comes from the cluster's Prometheus and the chart's catalog, as above: no query or level is smithtop's. A box appears only for components the install runs, learned from which catalog queries return series (no ClickHouse, no Agents box); a query Prometheus will not run is `no data`, never a healthy zero. Without Prometheus an instance admin key fills a summary from the admin API, else one line says what would fill the tab.

<picture>
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/langsmith-light.svg">
  <img alt="smithtop's LangSmith tab on a made-up staging cluster: the ingest queue box red with BacklogAge firing, the workspace below" src="docs/screenshots/langsmith-dark.svg">
</picture>

## Connections

A saved connection is a settings file for one context, as k9s keeps settings per context. It is `NAME.env`, `KEY=VALUE` lines, in `~/.config/smithtop` (`$SMITHTOP_HOME` moves it; a `.smithtop/` folder or `--dir PATH` replaces it). A file is a connection when it sets `KUBECONFIG` or `CONTEXT`. Plain `smithtop` uses the saved connection for the current context if there is one; `-C NAME` and `smithtop fleet` use them by name. Nothing is ever "active".

```bash
# ~/.config/smithtop/prod.env
KUBECONFIG=~/.kube/langsmith-prod
CONTEXT=arn:aws:eks:us-west-2:111122223333:cluster/prod
LANGSMITH_API_KEY_CMD=op read op://vault/prod/key
POSTGRES=prod-db.example.com
```

| Setting | Meaning |
| --- | --- |
| `KUBECONFIG`, `CONTEXT` | which cluster, as above |
| `CLOUD` | force the adapter |
| `SERVICE_ACCOUNT` | cloud identity for cloud metrics only, never for Kubernetes: a GCP service account to impersonate, or an AWS profile or role ARN |
| `CA_BUNDLE` | PEM file to trust instead of this machine's own store: only for a CA the operating system does not know (see the CA paragraph below) |
| `LANGSMITH_VERSION` | when it cannot be detected from the images |
| `POSTGRES`, `REDIS`, `SMITHDB_POSTGRES` | where the data stores are when they are outside the cluster: a host, or `namespace/name` of a workload or Service (LangSmith keeps them in Secrets, which smithtop never reads) |
| `TUNNEL` | the command that opens a tunnel to a private cluster; smithtop shows it when the API server does not answer, for you to run in another terminal, and never runs it |
| `REFRESH_SECONDS` | starting refresh rate |
| `PLACEHOLDERS` | `off` starts with no boxes for missing features (`p` changes it live); on by default |
| `LANGSMITH_API_KEY`, `LANGSMITH_API_KEY_CMD`, `LANGSMITH_API_KEY_ENV` | the key itself, a command that prints it, or the environment variable that holds it |

**The CA.** smithtop trusts what this machine trusts: the macOS keychain, the Windows certificate store, or the Linux system CAs (through [truststore](https://truststore.readthedocs.io)), as your browser does. An install behind your company's or the bare-metal lab's own CA works once that CA is trusted on this machine, with no setting. `CA_BUNDLE` (or `--ca`) is the override: a PEM file trusted instead of the system store. The kubeconfig's own certificate authority is unchanged and always comes from the kubeconfig.

**The API key** is optional: without it the cluster panels work, and the LANGSMITH block says `add a workspace API key: press K` in a muted line, not a warning (the verdict never mentions it). Press `K` in the dashboard: smithtop shows the URL the cluster names for LangSmith and asks whether the key may go there, opens the install's settings page in your browser (`<LangSmith URL>/settings`; when it has not found the URL it says to set one with `smithtop edit` instead), asks you to paste a key (hidden, Enter cancels), checks it with one read of the install, and saves it in the saved connection for this context, creating `~/.config/smithtop/<context>.env` (owner-only, with `KUBECONFIG` and `CONTEXT`) when there is none. A refused key says why and asks again. A workspace **Viewer** key is enough; an instance admin's key adds install-wide health. It is sent only to the URL you confirmed (`K` and `smithtop add` save it as `LANGSMITH_URL` in the connection, and `smithtop edit` changes it), never to one the cluster names alone, since anyone who can deploy to the cluster could name one. It goes only to https URLs (or plain http on this machine, for a port-forward), never across a redirect, and is never printed. `smithtop config` also takes a key, and `LANGSMITH_API_KEY_CMD` or `_ENV` keep nothing secret on disk.

**Trust.** Files must be owned by you and not writable by group or others, and a file holding a key must not be readable by them. `LANGSMITH_API_KEY_CMD` and `KUBECONFIG` (its exec plugin runs a program) are honoured only from the root folder or one named with `--dir`; a `.smithtop/` found by walking up from the working directory is refused for them.

## Minimum access

smithtop uses whatever identity the kubeconfig carries. Kubernetes access, on every platform:

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: smithtop-reader}
rules:
- apiGroups: [""]
  resources: [nodes]
  verbs: [get, list]
- apiGroups: [metrics.k8s.io]
  resources: [pods, nodes]
  verbs: [get, list]
# NOT read-only, and off in smithtop until turned on in `smithtop config` > Settings: volume use from
# each kubelet, only for a cluster with no Prometheus smithtop can read. Kubernetes cannot limit
# nodes/proxy to the stats path, so `get` on it also lets this identity run commands in any pod
# through the kubelet (exec, attach), bypassing pods/exec RBAC. Prefer services/proxy below.
# - apiGroups: [""]
#   resources: [nodes/proxy]
#   verbs: [get]
# optional, for an hour of history from the first frame and LangSmith's vitals, from the cluster's Prometheus:
# - apiGroups: [""]
#   resources: [services/proxy]
#   resourceNames: ["kube-prometheus-stack-prometheus:9090"]  # your Prometheus Service
#   verbs: [get]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: smithtop-reader}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: smithtop-reader}
subjects:
- {apiGroup: rbac.authorization.k8s.io, kind: Group, name: smithtop-reader}
```

Bind the built-in `view` ClusterRole to the same subject, cluster-wide: a `RoleBinding` is not enough, because smithtop lists pods in every namespace. `view` cannot read Secrets and smithtop never asks.

`get` on `services/proxy` for the Prometheus Service (the optional rule in the ClusterRole above) is what fills LangSmith's vitals and gives CPU, memory, network and volume history from the first frame. Without it smithtop falls back to metrics-server (history builds from the samples since it started) and to an instance admin's key for the vitals, and says so in the header and the LANGSMITH block.

| Platform | Kubernetes | Cloud metrics (optional, separate identity) |
| --- | --- | --- |
| EKS | an access entry with `AmazonEKSViewPolicy` cluster-wide, plus the ClusterRole above through an access entry `kubernetes_groups = ["smithtop-reader"]` (the view policy has neither `nodes` nor `metrics.k8s.io`) | `cloudwatch:GetMetricData`, `eks:ListClusters`, `eks:DescribeCluster`; optional `rds:DescribeDBInstances`, `rds:DescribeDBClusters`, `rds:DescribeDBSubnetGroups`, `elasticache:DescribeReplicationGroups`, `elasticache:DescribeCacheClusters`, `elasticache:DescribeCacheSubnetGroups`; `sts:AssumeRole` when `SERVICE_ACCOUNT` is a role ARN |
| GKE | `roles/container.viewer` plus the ClusterRole above for `nodes` and `metrics.k8s.io` | `roles/monitoring.viewer`; `roles/container.viewer` also, only when the context name is not gcloud's; optional `roles/cloudsql.viewer`, `roles/redis.viewer` |
| OpenShift | `cluster-reader` | `cluster-monitoring-view` for Prometheus, which needs a bearer token |
| Bare metal, AKS | the `view` ClusterRole and the ClusterRole above | none |

Cloud metrics use your ambient cloud login (`aws sso login`, `gcloud auth application-default login`), or `SERVICE_ACCOUNT` to act as a reader identity. Without them the Kubernetes panels still work.

### GKE reader service account

`terraform/gcp` creates a service account with `roles/monitoring.viewer` (and the optional Cloud SQL and Memorystore roles with `match_managed_datastores = true`) that the identities you list may impersonate. Review it, then:

```bash
cd terraform/gcp
cp terraform.tfvars.example terraform.tfvars   # set project and impersonators
terraform init && terraform apply
```

Put the `service_account` output in the connection's `SERVICE_ACCOUNT`. New grants can take a minute or two to work.

### OpenShift and OKD

`examples/openshift-reader.sh`, run once as a cluster admin, creates a namespace, a service account and two cluster role bindings (`cluster-reader`, `cluster-monitoring-view`), and writes a token kubeconfig. Each is labelled `app.kubernetes.io/managed-by=smithtop-reader`. The script stops if the namespace already exists: run it again with `REUSE=1` only when an earlier run made it (for a new token), because whoever made a namespace can mint tokens in it. An existing binding is reused only if it binds that service account alone. If the admin kubeconfig turns off TLS checks, the script stops unless you pass `ALLOW_INSECURE=1`, because the new kubeconfig would copy that. Remove it all with `REMOVE=1`, which deletes the bindings before the namespace: deleting only the namespace would leave cluster-wide bindings that a namespace of the same name, made later by anyone, would inherit. It changes the cluster, so read it first.

```bash
KUBECONFIG=<admin-kubeconfig> NAME=smithtop-reader examples/openshift-reader.sh ~/.kube/langsmith-<cluster> 720h
export KUBECONFIG=~/.kube/langsmith-<cluster>
smithtop
```

The token is read once at start and not renewed: when it expires, run the script again. A client-certificate kubeconfig reads the cluster but gets **no access** on Prometheus charts. Trust the ingress CA on this machine (as for a browser), or set `CA_BUNDLE` to it, when the apps ingress uses a private CA.

### LangSmith API key

A workspace Viewer key has every permission the panels use: `projects:read`, `runs:read`, `feedback:read`, `workspaces:read`. The instance health panel needs an instance admin's key (`organization:installation-operations:manage`) and is the one a Viewer key cannot read; keep an admin key to yourself.

## Troubleshooting

Run `smithtop --check`; read its first lines, which name the failing check. `SMITHTOP_DEBUG=1` adds the traceback.

| It says | Do |
| --- | --- |
| no kubeconfig or context found | `export KUBECONFIG=...` (see [Point it at a cluster](#point-it-at-a-cluster)), or pass `--kubeconfig` and `--context`; smithtop already looks in `~/.kube` for the install modules' files |
| LangSmith TLS certificate not trusted | trust the install's CA on this machine (the browser's store), or set `CA_BUNDLE` |
| credentials expired (exec plugin failed) | log in again as for `kubectl`: `aws sso login`, `gcloud auth login`, `oc login` |
| cannot reach the API server | wrong `server:` in the kubeconfig, or a private cluster: open your VPN or tunnel; set `TUNNEL` and smithtop shows the command that opens it |
| **no access**, naming a permission | the identity lacks it: see [Minimum access](#minimum-access) |
| `API key checksum does not match` or 403 from LangSmith | the key is for another install: press `K` to set it again |
| datastore **not visible** | the address is in a Secret: set `POSTGRES`, `REDIS` or `SMITHDB_POSTGRES` |
| the wrong adapter | `--cloud kubernetes` (or `CLOUD`) overrides detection |

## Development

```bash
make setup     # once: smithtop and its dev tools in .venv
make check     # ruff and the offline tests, as CI runs them
make run ARGS="--once"
```

Code is in `src/smithtop`: one adapter per platform in `src/smithtop/cloud` (`base.py` is the interface, `kubeconfig.py` the client every adapter reads Kubernetes through). Tests use fake clusters and need no access.
