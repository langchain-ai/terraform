# AGENTS.md: installing and setting up smithtop

This file is for a coding agent (Claude Code, Codex, Cursor and the like)
helping someone install smithtop and connect it to their first self-hosted
LangSmith install. README.md is the full manual; this is the short path,
plus the rules to follow while doing it.

The person uses three commands: **`smithtop config`** (add, check and edit
connections and their API keys), **`smithtop`** (the dashboard) and
**`smithtop fleet`** (every connection on one page). Point them to those.
The other subcommands (`add`, `edit`, `use`, `show`, `ls`, `rm`) exist for
scripts and for you, since the menu needs a terminal; don't teach them as
the way to use it.

smithtop is a read-only terminal dashboard. It reads a Kubernetes cluster
running LangSmith (GKE, EKS or OpenShift/OKD), the cloud's metrics, and
optionally LangSmith's own API, and changes nothing anywhere.

## Rules

- **Never see, print, log or pass on a LangSmith API key.** Don't ask the
  person to paste one into the chat, don't put one on a command line, and
  don't `cat` a connection file that may hold one: use `smithtop show NAME`,
  which masks it. The person adds the key themselves (see step 4).
- **Don't create or change cloud resources without the person's explicit OK**:
  no service accounts, IAM roles or bindings, EKS access entries, OpenShift
  service accounts or role bindings. `terraform/gcp` and
  `examples/openshift-reader.sh` create such things: explain what they make
  and let the person run them, or run them only once they say so.
- smithtop itself only reads. If a check says **no access**, report which
  role is missing (README "Minimum access"); don't grant it.
- Don't read Kubernetes Secrets or `.env` files other than smithtop's own
  connection files, and only through `smithtop show`.
- The dashboard is full-screen and waits for keys. To see what it shows
  without a terminal of your own, use `--check` and `--once` (step 5).

## 1. Install

Needs Python 3.11 or later (`python3 --version`; on macOS the system Python
may be older: use a newer one such as `python3.12`).

From smithtop's own folder (`utils/smithtop` in a checkout of the
repository, or an unzipped `smithtop-VERSION`):

```bash
python3 -m venv ~/.smithtop
~/.smithtop/bin/pip install .
mkdir -p ~/.local/bin && ln -sf ~/.smithtop/bin/smithtop ~/.local/bin/smithtop
smithtop --version
```

If `smithtop` isn't found, `~/.local/bin` isn't on PATH: use
`~/.smithtop/bin/smithtop`, or add `export PATH="$HOME/.local/bin:$PATH"` to
the shell's startup file (ask first; it's the person's file). `pipx install .`
(or `uv tool install .`) does the same in one step. To upgrade, run the
install line again from the new version's folder.

## 2. Sign in to the cloud

smithtop uses the person's existing cloud login; it stores no cloud
credentials. These logins open a browser, so the person runs them:

| Cloud | Sign in | Check it worked |
| --- | --- | --- |
| GKE | `gcloud auth application-default login` | `gcloud auth application-default print-access-token >/dev/null && echo ok` |
| EKS | `aws sso login --profile PROFILE` (or any working AWS credentials) | `aws sts get-caller-identity --profile PROFILE` |
| OpenShift/OKD | a kubeconfig with a **bearer token** (`oc login`, or one from `examples/openshift-reader.sh`); client-certificate kubeconfigs can't read the charts | `oc --kubeconfig FILE whoami` |

## 3. Gather the connection's settings

A connection needs two things, plus a few that depend on the cloud:

| Setting | What it is | How to find it |
| --- | --- | --- |
| `CLOUD` | `gcp`, `aws` or `openshift` | ask |
| `CLUSTER_ENDPOINT` | the Kubernetes API server: an IP or host, no `https://` needed | GKE: `gcloud container clusters describe NAME --location LOCATION --format='value(endpoint)'` · EKS: `aws eks describe-cluster --name NAME --query cluster.endpoint --output text` · OpenShift: `oc whoami --show-server` |
| `SERVICE_ACCOUNT` | GKE: the reader service account's email, which the person's login impersonates (blank: their own login). EKS: an AWS profile name or an IAM role ARN to assume (blank: the default credentials) | ask; for GKE, `terraform/gcp` creates one with the right roles |
| `KUBECONFIG` | OpenShift only: the kubeconfig file | ask |
| `CA_BUNDLE` | a PEM file, when LangSmith's URL (or OpenShift's ingress) uses a private CA | ask; leave out otherwise |
| `POSTGRES`, `REDIS`, `SMITHDB_POSTGRES` | where LangSmith's datastores are, when they're outside the cluster: a host, or `namespace/name` of a workload or Service | LangSmith keeps them in Secrets, which smithtop never reads, so ask, or read the helm values the person points you to. On EKS, adding the connection in `smithtop config` offers the RDS and ElastiCache endpoints in the cluster's VPC |
| `TUNNEL` | a command the person runs to reach a private cluster; smithtop only shows it | ask; leave out for public endpoints |

Every other setting has a default. README "Connections" lists them all.

## 4. Save the connection

The way to recommend: the person runs `smithtop config` in their terminal
and picks **Add a connection…**. It asks for each setting (on EKS it lists
likely datastores), the API key among them; then **Check what it can
reach** on the new connection runs the same check as step 5.

If you're setting it up for them, without a terminal of your own: write the
file yourself, readable by its owner only, then make it the active
connection. The folder is
`~/.config/smithtop/` unless `$SMITHTOP_HOME` or `$XDG_CONFIG_HOME` move it.

```bash
mkdir -p ~/.config/smithtop
umask 077
cat > ~/.config/smithtop/NAME.env <<'EOF'
CLOUD=gcp
CLUSTER_ENDPOINT=x.x.x.x
SERVICE_ACCOUNT=dash-reader@my-project.iam.gserviceaccount.com
EOF
chmod 600 ~/.config/smithtop/NAME.env
smithtop use NAME
smithtop show NAME
```

`NAME` is letters, digits, `.`, `_` or `-`. The person changes settings later
in `smithtop config` (the connection, then **Edit settings…**); you can use
`smithtop edit NAME SETTING=VALUE` (an empty value clears one).

**The LangSmith API key** is optional: without it the cluster panels work and
the LANGSMITH block says a key is needed. A workspace **Viewer** key is enough;
an instance admin's key adds install-wide health. The person adds it, so it
never passes through you. Tell them to choose one of:

- `smithtop config` in their own terminal: the connection, **Edit
  settings…**, **API key**, then type it (it isn't echoed); or
- a line in the file that fetches it, which you can write since it holds no
  secret: `LANGSMITH_API_KEY_CMD=op read op://VAULT/ITEM/credential` (any
  command that prints the key), or `LANGSMITH_API_KEY_ENV=VARIABLE` (an
  environment variable they export themselves).

`smithtop edit NAME LANGSMITH_API_KEY=...` is refused on purpose, so the key
never lands in shell history.

## 5. Check it

```bash
smithtop -C NAME --check
```

This fetches every panel once and prints a table: each panel's status, how
long it took, the permission it needs, and the error if any. It exits 0 when
nothing came back **no access** or **error**, else 1. Panels marked optional
(instance health without an admin key, for example) don't count.

Before any panel, smithtop checks the login, the API server and the CA
bundle, and stops with the reason and the fix, so read its first lines. The
usual ones:

| It says | Do |
| --- | --- |
| Application Default Credentials missing or expired | the person runs `gcloud auth application-default login` |
| AWS credentials expired | the person runs `aws sso login --profile PROFILE` |
| can't reach the cluster / doesn't resolve | the endpoint is wrong, or the cluster is private: the person opens their tunnel or VPN (the connection's `TUNNEL` is shown, never run) |
| no access, needs `roles/...` | the identity lacks that role: report it (README "Minimum access"); don't grant it |
| `API key checksum does not match` / 403 from LangSmith | the key is wrong or for another install: the person sets it again |
| not visible (a datastore) | it's in a Secret: set `POSTGRES`/`REDIS`/`SMITHDB_POSTGRES` |

To see the screen itself as text, without keys:

```bash
LINES=50 COLUMNS=200 smithtop -C NAME --once
```

## 6. Hand over

Tell the person the three commands:

```bash
smithtop config     # add, check and edit connections and API keys
smithtop            # the active connection's dashboard (q quits)
smithtop fleet      # every saved connection on one page
```

(`smithtop fleet --test` shows the fleet page with made-up clusters, for a
look without any access.)

Keys worth telling them: `←/→` or `1`/`2` switch tabs, `t`/`T` change the
time window, `Tab` then `↑/↓` scrolls a section, `u`/`U` the refresh rate,
`r` refreshes now, `q` quits. On the fleet page, `T` then `Enter` changes the
window LangSmith run totals cover (1h to 7d).

## Working on smithtop itself

```bash
make setup     # once, with uv 0.13.4 or later
make check     # ruff and the offline tests, as CI runs them
```

Code is in `src/smithtop`; one adapter per cloud in `src/smithtop/cloud`
(`base.py` is the interface). Tests use fake clusters and need no access.
