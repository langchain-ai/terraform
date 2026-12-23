# AGENTS.md: installing and setting up smithtop

For a coding agent (Claude Code, Codex, Cursor and the like) helping someone install smithtop and point it at their LangSmith install. README.md is the manual; this is the short path and the rules to follow on it.

smithtop is a read-only terminal dashboard. It reads the Kubernetes cluster that a kubeconfig context points at (EKS, GKE, OpenShift, AKS or bare metal), the cloud's metrics where it has an adapter, and optionally LangSmith's own API. It changes nothing anywhere. The person uses `smithtop`, `smithtop --check`, `smithtop fleet` and `smithtop config`.

## Rules

- **Never see, print, log or pass on a LangSmith API key.** Do not ask the person to paste one into the chat, put one on a command line, or `cat` a connection file that may hold one. The person adds it themselves (step 4): they press `K` in the dashboard.
- **Do not create or change cloud resources without the person's explicit OK**: no service accounts, IAM roles or bindings, EKS access entries, OpenShift service accounts or role bindings, no Kubernetes RBAC. `terraform/gcp` and `examples/openshift-reader.sh` create such things: explain what they make and let the person run them, or run them only once they say so.
- smithtop only reads. If a check says **no access**, report which permission is missing (README "Minimum access"); do not grant it.
- Do not read Kubernetes Secrets, or `.env` files other than smithtop's own connection files, and never `cat` a kubeconfig (it holds credentials).
- The dashboard is full-screen and waits for keys. To see what it shows without a terminal of your own, use `--check` and `--once` (step 3).

## 1. Install

Needs Python 3.11 or later and uv 0.13.4 or later (or pipx). From smithtop's folder (`utils/smithtop` in the repository):

```bash
make install
smithtop --version
```

If `smithtop` is not found, the tool directory is not on PATH: `uv tool update-shell` (the person's shell file, so ask first).

## 2. Point it at the cluster

smithtop reads the context `kubectl` points at. Check it with the person:

```bash
kubectl config current-context
kubectl get nodes
```

When kubectl has no current context and no `$KUBECONFIG`, smithtop finds the files the install modules wrote in `~/.kube` (`langsmith-*`, `*.yaml` kubeconfigs) and uses the only one, or lists several with the `export KUBECONFIG=...` line that picks one; do not read them yourself. If it is the wrong cluster or there is still no kubeconfig, the person makes the install's kubeconfig current (README "Point it at a cluster"): `source modules/aws/infra/scripts/set-kubeconfig.sh` for the Terraform AWS module, or the `aws eks update-kubeconfig`, `gcloud container clusters get-credentials`, `examples/openshift-reader.sh` or k3s copy shown there, always into `~/.kube/langsmith-<cluster>`. Never edit `~/.kube/config`. Logins that open a browser (`aws sso login`, `gcloud auth login`, `oc login`) are the person's to run. In your own shell, `export KUBECONFIG=~/.kube/langsmith-<cluster>` and, if needed, pass `--context NAME`.

## 3. Check it

```bash
smithtop --check
LINES=50 COLUMNS=200 smithtop --once     # the screen as text
```

`--check` fetches every panel once and prints each panel's status, time, the permission it needs and any error. It exits 0 when nothing came back **no access** or **error**. Before any panel it checks the login, the API server and the CA bundle and stops with the reason and fix: read its first lines. The usual ones:

| It says | Do |
| --- | --- |
| credentials expired | the person logs in as for `kubectl` (`aws sso login`, `gcloud auth login`, `oc login`) |
| cannot reach the API server | wrong `server:` in the kubeconfig, or a private cluster: the person opens their VPN or tunnel (smithtop shows a connection's `TUNNEL` command and never runs it) |
| no access, naming a permission | report it (README "Minimum access"); do not grant it |
| LangSmith TLS certificate not trusted | the person trusts the install's CA on this machine (the browser's store), or sets `CA_BUNDLE` |
| `API key checksum does not match` or 403 from LangSmith | the key is wrong or for another install: the person sets it again |
| datastore not visible | the address is in a Secret: set `POSTGRES`, `REDIS` or `SMITHDB_POSTGRES` in a saved connection |
| wrong adapter | `--cloud kubernetes` overrides detection |

## 4. Save settings and the API key (optional)

smithtop trusts the operating system's certificate store, so an install behind a private CA needs no setting once the person has trusted that CA on this machine; `CA_BUNDLE` is only an override. Settings a cluster cannot tell smithtop (a CA the system lacks, datastore addresses, a tunnel, cloud metrics identity, the API key) live in a saved connection, `NAME.env` in `~/.config/smithtop`, with `KUBECONFIG` or `CONTEXT` set. README "Connections" lists every setting. You may write the file, owner-only, with no secret in it:

```bash
mkdir -p ~/.config/smithtop && umask 077
cat > ~/.config/smithtop/NAME.env <<'EOF2'
KUBECONFIG=~/.kube/langsmith-CLUSTER
CONTEXT=CONTEXT_NAME
CA_BUNDLE=~/ca.pem
EOF2
```

The LangSmith key is optional (without it the cluster panels work, and the dashboard says `add a workspace API key: press K`, which is information, not a fault). A workspace Viewer key is enough. The person adds it: pressing `K` in the dashboard in their own terminal (it opens the install's settings page, takes a hidden paste, checks it and saves it for the context), or in `smithtop config`, or by you writing a line that fetches it, `LANGSMITH_API_KEY_CMD=op read op://VAULT/ITEM/credential` or `LANGSMITH_API_KEY_ENV=VARIABLE`. `LANGSMITH_API_KEY_CMD` and `KUBECONFIG` are honoured only from the root folder or one named with `--dir`; files must be owned by the person and not group or world writable.

## 5. Hand over

```bash
smithtop           # the dashboard of the current context (q quits)
smithtop fleet     # every saved connection on one page
smithtop config    # saved connections, API keys, and Settings (colours, kubelet volume use)
```

Keys: `Left`/`Right` or `1`, `2` and `3` switch tabs (Glance, Cluster, LangSmith), `t`/`T` the time window, `Tab` then `Up`/`Down` (or `j`/`k`) scrolls a section, `u`/`U` the refresh rate, `p` turns the placeholders for missing features off and on, `r` refreshes now, `K` adds the API key (only listed while there is none), `q` quits. `smithtop fleet --test` shows the fleet page with made-up clusters.

## Working on smithtop itself

```bash
make setup     # once
make check     # ruff and the offline tests, as CI runs them
```

Code is in `src/smithtop`; the vitals' queries and levels are the chart's, vendored in `src/smithtop/catalog` (refresh with `make catalog REF=<ref>`, never edit); one adapter per platform in `src/smithtop/cloud` (`base.py` is the interface). Tests use fake clusters and need no access.
