#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# Paths, the tools a command needs, Terraform with the secrets it reads, its outputs, and ssh to the
# box. Sourced by bin/lite.
# shellcheck disable=SC2034  # the paths are read by the files bin/lite sources after this one

LITE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# The shape a verb acts on, box or cluster: each a Terraform root of its own, with its settings, state and
# secrets beside it. Its Makefile says which.
SHAPE="${LITE_SHAPE:-box}"
# The module's own verbs that need a root (render's cases, pins' versions) read the box's.
ROOT="$LITE/$([[ "$SHAPE" == module ]] && echo box || echo "$SHAPE")"
BUILD="$LITE/build"
# Experiments' runs: evidence, kept apart from build/, which holds only what can be made again.
RESULTS="$LITE/results"
DATASTORES_CHART="$LITE/../baremetal/charts/datastores"

# A box holds any number of installs, each a name. box/installs/<name>/ keeps one install's settings
# (terraform.tfvars), its secrets and the files make up writes for it; Terraform keeps its state as a
# workspace of that name, in box/ and in box/<cloud>, and the name is the Lite's. make use NAME=<name>
# selects the install every verb acts on; NAME=<name> on one command acts on that one alone. With one
# folder for one install, a second box meant a second checkout of the repository.
INSTALLS="$LITE/box/installs"
NAME_PATTERN='^[a-z]([a-z0-9-]{0,39}[a-z0-9])?$'
if [[ "$SHAPE" == box ]]; then
  INSTALL="${NAME:-$(cat "$INSTALLS/.selected" 2>/dev/null || true)}"
  INSTALL_DIR="$INSTALLS/$INSTALL"
  VARS_FILE="$INSTALL_DIR/terraform.tfvars"
  SECRETS_FILE="$INSTALL_DIR/.secrets.env"
  RESOLVED_FILE="$INSTALL_DIR/resolved.auto.tfvars.json"
  PLAN_FILE="$BUILD/$INSTALL.plan.out"
else
  INSTALL="" INSTALL_DIR="" VARS_FILE="$ROOT/terraform.tfvars"
  SECRETS_FILE="$ROOT/.secrets.env"
  # The module's own verbs (render, pins) resolve versions for themselves, never into an install's.
  RESOLVED_FILE="$([[ "$SHAPE" == module ]] && echo "$BUILD/resolved.auto.tfvars.json" || echo "$ROOT/resolved.auto.tfvars.json")"
  PLAN_FILE="$BUILD/$SHAPE.plan.out"
fi

# Each tool a command needs, the oldest version that works, and how to read it: checked up front, as a
# missing tool used to surface halfway through as "command not found".
# shellcheck disable=SC2016  # each probe runs later, through bash -c
TOOLS='terraform 1.12 terraform version -json | python3 -c "import json,sys; print(json.load(sys.stdin)[\"terraform_version\"])"
helm 3.12 helm version --template "{{.Version}}"
python3 3.9 python3 -c "import platform; print(platform.python_version())"
ssh 0 echo 0
curl 0 echo 0
uv 0.13.4 uv --version | cut -d" " -f2
kubectl 1.28 kubectl version --client -o json | python3 -c "import json,sys; print(json.load(sys.stdin)[\"clientVersion\"][\"gitVersion\"])"
shellcheck 0.9 shellcheck --version | awk "/^version:/ {print \$2}"'

version_at_least() {
  python3 - "$1" "$2" <<'EOF'
import re, sys
have, want = ([int(x) for x in re.findall(r"\d+", v)[:3]] for v in sys.argv[1:])
sys.exit(0 if have + [0] * (3 - len(have)) >= want + [0] * (3 - len(want)) else 1)
EOF
}

need() {
  local tool line min probe have problems=()
  for tool in "$@"; do
    # A tool with no row (tar) is only checked for being installed: grep found no row for tar, and under
    # set -e that ended make up in silence after the apply.
    line="$(grep "^$tool " <<<"$TOOLS" || true)"
    min="$(awk '{print $2}' <<<"$line")"
    probe="$(cut -d' ' -f3- <<<"$line")"
    if ! command -v "$tool" >/dev/null 2>&1; then
      problems+=("$tool is not installed")
    elif [[ -n "$min" && "$min" != 0 ]]; then
      have="$(bash -c "$probe" 2>/dev/null || echo 0)"
      version_at_least "${have#v}" "$min" || problems+=("$tool is ${have#v}; Lite needs $min or later")
    fi
  done
  ((${#problems[@]} == 0)) || fail "missing tools" "${problems[@]}" "OPERATE.md, On your laptop, lists what each is for."
}

# Terraform in the shape's root, with the license key and tunnel token passed as TF_VAR_ environment variables,
# never as -var arguments, which any process on the machine could read.
tf() {
  local line
  if [[ -f "$SECRETS_FILE" ]]; then
    # Split at the first = by hand: IFS='=' read drops a value's trailing =, which cut the padding off a
    # base64 tunnel token.
    while IFS= read -r line; do
      case "${line%%=*}" in
        LANGSMITH_LICENSE_KEY) export TF_VAR_langsmith_license_key="${line#*=}" ;;
        TUNNEL_TOKEN) export TF_VAR_tunnel_token="${line#*=}" ;;
        # One JSON object, a box's store_credentials or a cluster's keyed by tenant (OPERATE.md, Stores of your own).
        STORE_CREDENTIALS) export TF_VAR_store_credentials="${line#*=}" ;;
      esac
    done <"$SECRETS_FILE"
  fi
  # Its backend's record, not the folder: terraform test makes .terraform without a backend, and a root it
  # had run in refused every command until init (box/aws, 2026-12-02).
  if [[ ! -f "$ROOT/.terraform/terraform.tfstate" && "${1:-}" != init ]]; then
    mkdir -p "$BUILD"
    TF_WORKSPACE='' terraform -chdir="$ROOT" init -input=false >"$BUILD/init.log" 2>&1 ||
      fail "terraform init failed" "its output: build/init.log"
  fi
  if [[ -n "$INSTALL" ]]; then
    install_tf "$ROOT" "$INSTALL_DIR" "$@"
  else
    terraform -chdir="$ROOT" "$@"
  fi
}

# Terraform in a root (box/ or box/<cloud>) as one install: its workspace, made the first time, and its
# files as -var-file to the commands that read variables; box/ itself holds no install's settings, so a
# plan of one never reads another's.
install_tf() {
  local dir="$1" files="$2" f vars=()
  shift 2
  TF_WORKSPACE='' terraform -chdir="$dir" workspace list 2>/dev/null | tr -d ' *' | grep -qx "$INSTALL" ||
    TF_WORKSPACE='' terraform -chdir="$dir" workspace new "$INSTALL" >/dev/null ||
    fail "could not make the Terraform workspace $INSTALL in ${dir#"$LITE"/}" "make tf ARGS=\"workspace list\" shows the ones there."
  case "${1:-}" in
    plan | console | destroy | import | refresh)
      for f in "$files/terraform.tfvars" "$files"/*.auto.tfvars.json; do
        [[ -f "$f" ]] && vars+=("-var-file=$f")
      done ;;
  esac
  TF_WORKSPACE="$INSTALL" terraform -chdir="$dir" "$1" ${vars[@]+"${vars[@]}"} "${@:2}"
}

# The box verbs act on an install: one is selected, or named on the command.
need_install() {
  [[ "$SHAPE" != box || -n "$INSTALL" ]] || fail "no install selected" "make use NAME=<name> selects one, or makes it: make use lists those here."
  [[ "$SHAPE" != box ]] || [[ "$INSTALL" =~ $NAME_PATTERN ]] ||
    fail "NAME=$INSTALL is not an install's name" "lowercase letters, digits and hyphens, starting with a letter, ending with a letter or digit, at most 41 characters."
}

tf_output() {
  tf output -json "$1" 2>/dev/null || fail "no Terraform output $1" "run make up first."
}

# An expression evaluated against the configuration with no apply, for what preflight reads before a
# machine exists. console prints jsonencode's result as an HCL string, so it is decoded twice: decoded
# only once, a user read "reed" with its quotes and ssh took "" for a port.
# Before anything deletes an install's data: say what goes and what stays, then take the install's name,
# typed or as CONFIRM=<name>. YES=1 is never enough to delete data. "Type the install's name" alone left a
# person asking what it meant and what they were agreeing to.
confirm_delete() {
  local name="$1" deletes="$2" keeps="$3" typed
  field "deletes" "$deletes"
  field "keeps" "$keeps"
  printf '\n'
  typed="${CONFIRM:-}"
  [[ -n "$typed" ]] || read -r -p "  To go ahead, type the install's name ($name), or press Ctrl-C to stop: " typed
  [[ "$typed" == "$name" ]]
}

# GUARDED: the addresses the plans so far would delete or replace that hold data (summary.py --destructive);
# CONFIRMED: those the name was typed for. A plan made again after the machine or cluster changed asks
# again only for what it adds.
GUARDED="" CONFIRMED=""

# A new plan from the start: nothing guarded or confirmed yet.
reset_guard() { GUARDED="" CONFIRMED=""; }

guard() {
  local a list
  [[ "$1" != - ]] || return 0
  IFS=, read -ra list <<<"$1"
  for a in "${list[@]}"; do [[ ",$GUARDED," == *",$a,"* ]] || GUARDED+="${GUARDED:+,}$a"; done
}

# plan_changes VAR < PLAN_JSON: VAR gets the plan's count of changes, and what it would lose joins GUARDED.
# Captured apart from read: inside read's here-string a failed summary read as no changes, so the guard asked
# nothing, make up skipped the apply, and an upgrade's versions were saved as applied.
plan_changes() {
  local out count guarded
  out="$(python3 "$LITE/lib/summary.py" --destructive)" || fail "could not read the plan's changes" "make plan VERBOSE=1 shows the plan."
  read -r count guarded <<<"$out"
  [[ "$count" =~ ^[0-9]+$ && -n "$guarded" ]] || fail "could not read the plan's changes: $out" "make plan VERBOSE=1 shows the plan."
  printf -v "$1" '%s' "$count"
  guard "$guarded"
}

confirm_destructive() {
  local name="$1" other_plan="${2:-}"
  [[ -n "$GUARDED" && "$GUARDED" != "$CONFIRMED" ]] || return 0
  [[ -n "$name" ]] || { rm -f "$PLAN_FILE" "$other_plan"; fail "could not determine the install name: nothing changed"; }
  confirm_delete "$name" "the resources marked above: a replaced machine, disk or node pool, a removed tenant or a replaced password loses stored traces or locks LangSmith out of them" \
    "check your backups before continuing; this command does not restore data" ||
    { rm -f "$PLAN_FILE" "$other_plan"; fail "nothing changed" "the name did not match; use CONFIRM=$name to authorize the listed changes."; }
  CONFIRMED="$GUARDED"
}

# A Terraform expression's value as the shell compares it: a string as itself, a bool as Terraform spells it.
# Python printed a bool as True, a bool being an int, and sender = true never read as true (Robin, @robin-agent,
# terraform#591).
tf_eval() {
  tf console <<<"jsonencode($1)" 2>/dev/null | python3 -c 'import json,sys
v = json.loads(json.loads(sys.stdin.read()))
print("" if v is None else json.dumps(v) if isinstance(v, bool) else v if isinstance(v, (str, int, float)) else json.dumps(v))'
}

json_get() {
  python3 -c 'import json,sys
v = json.load(sys.stdin)
for k in sys.argv[1:]: v = v[k]
print(json.dumps(v) if isinstance(v, (dict, list)) else v)' "$@"
}

# ssh_to USER HOST PORT: ssh with a deadline. BatchMode fails on a missing key rather than prompting,
# ConnectTimeout and ServerAlive end an unreachable or vanished box, accept-new learns a fresh key once
# and still refuses a changed one. An empty user or port is left to ~/.ssh/config: passing them always
# overrode an alias's own User and Port.
ssh_to() {
  SSH_TARGET="${1:+$1@}$2"
  SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new
    -o ServerAliveInterval=30 -o ServerAliveCountMax=4)
  [[ -z "$3" || "$3" == None ]] || SSH_OPTS+=(-p "$3")
}

# pin_host_key HOST KEY: check the box's key strictly, in a known_hosts of its own. An instance Lite made
# has the key make up read from its console; a machine of your own has one when ssh_host_key names it, and otherwise
# keeps accept-new. HostKeyAlias makes HOST the name looked up: an ssh alias resolves to its HostName, which
# the file would not have held.
pin_host_key() {
  [[ -n "$2" ]] || return 0
  mkdir -p "$BUILD"
  printf '%s %s\n' "$1" "$2" >"$BUILD/known_hosts"
  SSH_OPTS=("${SSH_OPTS[@]/StrictHostKeyChecking=accept-new/StrictHostKeyChecking=yes}" -o UserKnownHostsFile="$BUILD/known_hosts" -o HostKeyAlias="$1")
}

# dns_points DOMAIN TARGET: whether DOMAIN resolves where TARGET does, TARGET an address or a load balancer's
# name; prints the domain's addresses, or nothing. 0 where it does, 1 where it points elsewhere, 2 where it does
# not resolve. Let's Encrypt asks the domain for its HTTP challenge: pointed elsewhere, as at a box make down
# released, the challenge went there and the install served Traefik's own certificate (2026-12-03).
dns_points() {
  python3 - "$1" "$2" <<'PY'
import socket, sys
def addresses(name):
    try:
        return {a[4][0] for a in socket.getaddrinfo(name, 443, socket.AF_INET, socket.SOCK_STREAM)}
    except OSError:
        return set()
have, want = addresses(sys.argv[1]), addresses(sys.argv[2])
print(" ".join(sorted(have)))
sys.exit(2 if not have else 0 if have & want else 1)
PY
}

ssh_from_outputs() {
  local s
  s="$(tf_output ssh)"
  ssh_to "$(json_get user <<<"$s" | sed 's/^None$//')" "$(json_get host <<<"$s")" "$(json_get port <<<"$s")"
  pin_host_key "$(json_get host <<<"$s")" "$(json_get host_key <<<"$s" | sed 's/^None$//')"
  # A machine Lite made logs in with the key it made (box/aws, box/azure, box/gcp), and no other.
  [[ -n "$INSTALL" && -f "$INSTALL_DIR/login_key" ]] && SSH_OPTS+=(-i "$INSTALL_DIR/login_key" -o IdentitiesOnly=yes)
  return 0
}

# A new instance takes a minute or two to answer on sshd; the install's first ssh failed there.
wait_for_ssh() {
  local deadline=$((SECONDS + 240))
  until ssh "${SSH_OPTS[@]}" -o ConnectTimeout=5 "$SSH_TARGET" true 2>/dev/null; do
    ((SECONDS < deadline)) || { echo "no ssh to $SSH_TARGET after 4 minutes"; return 1; }
    sleep 5
  done
}

# A refused sudo -v ends the session: chained with && into COMMAND, a down whose touch timed out ran
# the rest of its list, returned the last command's status, and reported every volume removed while
# k3s still ran.
# ssh_root WHY COMMAND: root on the box, only to install, upgrade or remove k3s. -t and sudo -v ask once,
# up front, so a password or a security key's touch works (a sudo that needed a touch failed without
# them). It says why root is asked for, and that it was granted, so a long install after a touch is not
# a silent wait.
# -q: ssh's own "Connection to <host> closed." ended every root step. Exit 3 is a refused root, told
# apart from a step that failed (the box says which) and a dropped connection (ssh's 255).
ssh_root() {
  printf '\n  %-18s %s%s%s\n' root "$DIM" "$1" "$OFF"
  # sudo -n true first: a cloud image's user may sudo without a password, but sudo -v asks for one unless
  # every rule for the user is passwordless, and Ubuntu's sudo group rule is not; on EC2 it asked for a
  # password the ubuntu user does not have (2026-12-02).
  ssh -q -t "${SSH_OPTS[@]}" "$SSH_TARGET" \
    "{ sudo -n true 2>/dev/null || sudo -v; } || exit $ROOT_REFUSED; printf '  %-18s %s %sgranted%s\n\n' root \"on \$(hostname)\" '$GREEN' '$OFF'; $2"
}
ROOT_REFUSED=3

# root_failed STATUS VERB: what an ssh_root that did not succeed means, said plainly. A step that failed
# on the box has already said which and why, with its log; only what to do next is left.
root_failed() {
  case "$1" in
    "$ROOT_REFUSED") fail "root was not granted on $SSH_TARGET: nothing changed" "touch the key, or type the password, when sudo asks; then make $2 again." ;;
    255) fail "the ssh connection to $SSH_TARGET dropped" "make $2 again: it picks up where it stopped." ;;
    *) next "make $2 again picks up where it stopped; make status shows the box as it is"; exit 1 ;;
  esac
}

# Defines k on the box: kubectl as the ssh user, with the kubeconfig the install gave it. k3s kubectl
# reads root's /etc/rancher/k3s/config.yaml first and warned "permission denied" on every call as the
# ssh user; an empty K3S_CONFIG_FILE and the kubeconfig in KUBECONFIG silence it.
# shellcheck disable=SC2016  # expands on the box
BOX_K='k() { K3S_CONFIG_FILE=/dev/null KUBECONFIG="$HOME/.kube/langsmith-lite.yaml" k3s kubectl "$@"; }
if [ ! -r "$HOME/.kube/langsmith-lite.yaml" ]; then echo "no kubeconfig for $(id -un) on this box: run make up."; exit 1; fi'
