#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# Changing Lite itself: render and check. Sourced by bin/lite.

# Every release through its real chart, at the resolved versions with their values layers, for each case in
# box/tests/render-*.tfvars (a box) and install/tests/render-*.tfvars (a cluster's tenant, which sets keys no
# box does: its placement on every Deployment and Job): what terraform test cannot see is whether the charts
# accept the values. Needs the Helm repos, so it is not in check.
cmd_render() {
  need terraform helm python3 curl
  heading "render" "every release through its real chart, for each case in box/tests and install/tests"
  start_log "$BUILD/logs"
  resolve_versions
  local vars label work root output
  work="$(mktemp -d)"
  # Expanded now: a local is gone by the time EXIT runs (see install_bundle).
  # shellcheck disable=SC2064
  trap "rm -rf '$work'" EXIT
  for vars in "$LITE"/box/tests/render-*.tfvars "$LITE"/install/tests/render-*.tfvars; do
    root="$(dirname "$(dirname "$vars")")"
    label="$(basename "$root")-$(basename "$vars" .tfvars)"
    # A box names its releases values; the unit alone, releases.each.
    output="$([[ "$(basename "$root")" == box ]] && echo values || echo releases.each)"
    run "${label#*render-}" "plan the case" render_plan "$root" "$vars" "$work/$label.plan"
    terraform -chdir="$root" show -json "$work/$label.plan" | python3 -c '
import json, sys
out = sys.argv[1]
# The output as the plan knows it: its known parts (output_changes after). A value derived from a credential
# not yet generated, such as the Secrets hash on the pods, is unknown in a root with no state, and planned_values
# then leaves the whole output out.
name, *path = sys.argv[2].split(".")
releases = json.load(sys.stdin)["output_changes"][name]["after"]
for key in path:
    releases = releases[key]
for name, r in releases.items():
    json.dump(r["values"], open(f"{out}/{name}.json", "w"))
    open(f"{out}/{name}.layer.yaml", "w").write(r["layer"] or "{}\n")
    c = r["chart"]
    print(name, r["namespace"], c.get("repo", "-"), c["chart"], c.get("version", "-"))
' "$work" "$output" >"$work/releases"
    while read -r name ns repo chart version; do
      run "$name" "helm template, ${label#*render-}" render_one "$work" "$name" "$ns" "$repo" "$chart" "$version"
    done <"$work/releases"
    # A box's Traefik; a tenant's ingress is its cluster's.
    [[ "$(basename "$root")" != box ]] || run traefik "k3s's Traefik with Lite's settings, ${label#*render-}" render_traefik "$work" "$work/$label.plan"
  done
  printf '\n'
}

# One case planned in its own root, with the versions render resolved.
render_plan() {
  [[ -d "$1/.terraform" ]] || terraform -chdir="$1" init -input=false >/dev/null || return 1
  terraform -chdir="$1" plan -input=false -lock=false -var-file="$2" -var-file="$RESOLVED_FILE" -out="$3"
}

# Lite's Traefik settings over k3s's own, against the chart the pinned k3s release bundles (its manifest
# names it and carries k3s's values). k3s's build, not upstream's: upstream 40.1.0 refuses the newer
# Traefik image k3s runs with it.
render_traefik() {
  local work="$1" plan="$2" k3s manifest version
  k3s="$(json_get k3s_version <<<"$(terraform -chdir="$LITE/box" show -json "$plan" | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["planned_values"]["outputs"]["box"]["value"]))')")"
  manifest="$(curl -fsS --max-time 30 "https://raw.githubusercontent.com/k3s-io/k3s/${k3s//+/%2B}/manifests/traefik.yaml")" || return 1
  version="$(sed -n 's|.*/static/charts/traefik-\([0-9][^/]*\)\.tgz|\1|p' <<<"$manifest" | tail -1)"
  [[ -n "$version" ]] || { echo "no Traefik chart version in k3s $k3s's manifest"; return 1; }
  awk '/name: traefik$/ { t = 1 } t && /valuesContent: \|-/ { v = 1; next } v && /^  [a-z]/ { exit } v { sub(/^    /, ""); print }' <<<"$manifest" >"$work/traefik.k3s.yaml"
  terraform -chdir="$LITE/box" show -json "$plan" | python3 -c 'import json,sys; json.dump(json.load(sys.stdin)["planned_values"]["outputs"]["box"]["value"]["traefik_values"], open(sys.argv[1], "w"))' "$work/traefik.lite.json"
  echo "k3s $k3s bundles Traefik chart $version"
  helm template traefik traefik --repo https://k3s-io.github.io/k3s-charts --version "$version" -n kube-system \
    -f "$work/traefik.k3s.yaml" -f "$work/traefik.lite.json"
}

render_one() {
  local work="$1" name="$2" ns="$3" repo="$4" chart="$5" version="$6" args
  if [[ "$name" == datastores ]]; then args=("$DATASTORES_CHART"); else args=("$chart" --repo "$repo" --version "$version"); fi
  helm template "$name" "${args[@]}" -n "$ns" -f "$work/$name.json" -f "$work/$name.layer.yaml"
}

# The files git tracks, as CI sees them: -recursive also read a person's own terraform.tfvars, which
# is gitignored, and failed check on a hand-typed box = "l".
check_fmt() {
  local files
  # Files as they are on disk: the index still lists a file moved or deleted until the change is committed.
  files="$(cd "$LITE" && git ls-files --cached --others --exclude-standard -- '*.tf' '*.tftest.hcl' '*/tests/*.tfvars' | while read -r f; do [[ ! -f "$f" ]] || echo "$f"; done)"
  [[ -n "$files" ]] || { echo "git lists no Terraform files under modules/lite"; return 1; }
  # shellcheck disable=SC2086  # one file a word; none has a space
  (cd "$LITE" && terraform fmt -check $files)
}

# Every Lite root with tests: install/ (one Lite, apart from any shape), box/ and its machines, cluster/
# and its clusters. scripts/plan-tests.sh plans one infra/ root a module and skips Lite for this. Each runs in one
# copy of the module, for the reasons that script gives (no person's tfvars or state, no init under whoever
# ran it), and a whole copy, since every root reaches ../install.
root_tests() {
  local work dir status=0 dirs=()
  work="$(mktemp -d)"
  # shellcheck disable=SC2064  # $work expanded now
  trap "rm -rf '$work'" RETURN
  (cd "$LITE" && git ls-files --cached --others --exclude-standard -- '*.tf' '*.tftest.hcl' '*.yaml' '*.json' | while read -r f; do [[ ! -f "$f" ]] || echo "$f"; done) |
    (cd "$LITE" && tar -cf - -T -) | tar -C "$work" -xf - || { echo "could not copy the module"; return 1; }
  while IFS= read -r dir; do dirs+=("${dir%/tests}"); done < <(cd "$work" && find . -type d -name tests -not -path '*/.terraform/*' | sed 's|^\./||' | sort)
  ((${#dirs[@]})) || { echo "no root with tests under modules/lite"; return 1; }
  for dir in "${dirs[@]}"; do
    echo "== $dir"
    (cd "$work/$dir" && terraform init -backend=false -input=false -no-color >/dev/null && terraform test -no-color) || status=1
  done
  return "$status"
}

cmd_check() {
  need terraform python3 shellcheck uv
  heading "check" "offline, as CI runs it"
  start_log "$BUILD/logs"
  run fmt "terraform fmt" check_fmt
  run validate "validate and tflint (scripts/check.sh)" bash "$LITE/../../scripts/check.sh" modules/lite
  run tests "the plan tests of every root: install, box and its machines, cluster and its clusters" root_tests
  run shell "shellcheck" shellcheck -S style -x "$LITE/bin/lite" "$LITE"/lib/*.sh "$LITE"/box/machine/*.sh
  run iam "the AWS policies fit as managed policies, cover what the box makes, each held to its install" check_iam_policy
  run quality "Python: tests, cc < 15, crap < 30, no dead code" check_python
  # A figure draws its numbers from SIZING.md and its steps from box/machine/install.sh: one whose source moved
  # is stale, and the docs would show the old number.
  run figures "the docs' figures match their sources" uv run --quiet --project "$LITE/../../utils/langsmith-sizing" python "$LITE/diagrams/draw.py" --check
  run experiments "OPERATE.md lists every experiment in experiments/" check_experiments_listed
  run params "the sizing package's decisions Lite carries are the package's" check_sizing_params
  printf '\n'
}

# The install cannot read utils/langsmith-sizing at plan time (every root reaches ../install alone, and the
# module is hashed into each deployment), so a decision of the package's it applies is carried in sizes.yaml
# and held to the package's value here: a copy left to itself drifts.
check_sizing_params() {
  uv run --quiet --project "$LITE/../../utils/langsmith-sizing" python - "$LITE/install/sizes.yaml" <<'PY'
import sys
import yaml
from langsmith_sizing import params

carried = {"queue_priorities": "configure.queue_priorities"}
sizes = yaml.safe_load(open(sys.argv[1]))
package = params.values(params.load())
bad = [f"sizes.yaml {mine} is {sizes.get(mine)!r}, the package's {theirs} {package[theirs]!r}" for mine, theirs in carried.items() if sizes.get(mine) != package[theirs]]
print("\n".join(bad) or "every carried decision matches the sizing package")
sys.exit(1 if bad else 0)
PY
}


# Each AWS policy as managed policies AWS accepts, and held to what this install tagged. A managed policy holds
# 6,144 characters without spaces: the box's one file had grown to 10,258, so the documented create-policy
# failed, and merging statements to fit would have let RunInstances reach any subnet again. So each policy is
# parts (iam-policy-N.json), every statement as written. Every resource type the box makes has a statement,
# its Sid the type in CamelCase; and only the named statements go without a condition: the discovery reads, a
# launch's AMI, the DLM role by name,
# and AWS Backup's backup-storage:MountCapsule, which AWS documents only on every resource.
# An unconditioned RunInstances on subnet/* and AssociateAddress on network-interface/* let an operator reach
# another team's network and workloads.
check_iam_policy() {
  python3 - "$LITE" <<'PY'
import glob, json, re, sys
lite, problems = sys.argv[1], []
allowed = {"box/aws": ["AwsInstanceRunWith", "Read", "ReadTheDlmDefaultRole"], "cluster/aws": ["AwsBackupVaultStorage", "Read"]}
for root, open_ok in allowed.items():
    parts = sorted(glob.glob(f"{lite}/{root}/iam-policy-*.json"))
    if not parts:
        problems.append(f"{root}: no iam-policy-N.json")
        continue
    statements = []
    for part in parts:
        doc = json.load(open(part))
        size = len(json.dumps(doc, separators=(",", ":")))
        if size > 6144:
            problems.append(f"{part.removeprefix(lite + '/')}: {size} characters, past a managed policy's 6,144")
        statements += doc["Statement"]
    unconditioned = sorted(s["Sid"] for s in statements if "Condition" not in s)
    if unconditioned != open_ok:
        problems.append(f"{root}: statements without a condition beyond those allowed: {unconditioned}")
    if root == "box/aws":
        sids = {s["Sid"] for s in statements}
        types = set(re.findall(r'^resource "(aws_\w+)"', open(f"{lite}/{root}/main.tf").read(), re.M))
        missing = sorted(t for t in types if "".join(w.capitalize() for w in t.split("_")) not in sids)
        if missing:
            problems.append("box/aws: no statement for: " + ", ".join(missing))
        # The AMI alone: an untagged network-interface/* let a launch take another network's interface and
        # skip the subnet and security group it is held to (Corridor, terraform#591).
        launch = next((s["Resource"] for s in statements if s["Sid"] == "AwsInstanceRunWith"), None)
        if launch != ["arn:aws:ec2:*::image/*"]:
            problems.append(f"box/aws: the unconditioned launch reaches more than the AMI: {launch}")
print("\n".join(problems) or "each policy fits as managed policies; every box resource has its statement; every statement that changes something is held to its install")
sys.exit(1 if problems else 0)
PY
}

# Every definition in experiments/ is a make target (box/Makefile); one OPERATE.md does not list could be
# run with nobody told what it answers.
check_experiments_listed() {
  local f name missing=()
  for f in "$LITE"/experiments/*.yaml; do
    name="$(basename "$f" .yaml)"
    grep -q "^| \`make $name\` |" "$LITE/OPERATE.md" || missing+=("$name")
  done
  ((${#missing[@]} == 0)) || { echo "OPERATE.md, Proving it works, lacks: ${missing[*]}"; return 1; }
  echo "every experiment is listed"
}

# radon, coverage and vulture come from uv's cache, never installed into the system.
check_python() {
  local q="$BUILD/quality" tools=(uv run --quiet --no-project --with radon --with coverage --with vulture)
  mkdir -p "$q"
  # Every tool runs from lib/: from two places, coverage and radon name files differently and every
  # file read as untested.
  (
    cd "$LITE/lib" || exit 1
    PYTHONPATH=. "${tools[@]}" coverage run --data-file="$q/.coverage" --source=. --omit='tests/*' -m unittest discover -s tests -q &&
      "${tools[@]}" coverage json --data-file="$q/.coverage" -o "$q/coverage.json" -q &&
      "${tools[@]}" radon cc -j -e 'tests/*' . >"$q/radon.json" &&
      "${tools[@]}" vulture . --exclude tests --min-confidence 80 &&
      python3 quality.py "$q/radon.json" "$q/coverage.json"
  )
}
