#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# Versions: each chart line in install/pins.yaml resolved against its live Helm repo, and the bare-metal
# module's datastores chart packaged. Sourced by bin/lite.
#
# Other modules resolve LangSmith's line at deploy; Lite resolves before the plan, so the plan, the box
# and the dashboard tag name the same exact version. helm show chart --repo reads a repo's index
# without adding it to anyone's helm configuration.

# A top-level key of a Chart.yaml. Anchored at the line's start: dependencies carry their own indented
# version keys, and an unanchored match read prometheus's alertmanager subchart as the chart (2.5.1).
chart_field() { awk -v f="^$1:" '$0 ~ f { gsub(/["\047]/, "", $2); print $2; exit }'; }

# pins.yaml as JSON, through Terraform's YAML reader, so no YAML library is needed.
pins_json() { tf_eval 'yamldecode(file("../install/pins.yaml"))' || fail "could not read install/pins.yaml" "check install/pins.yaml is valid YAML."; }

pinned_charts() {
  python3 -c 'import json,sys
for n, c in json.loads(sys.argv[1])["charts"].items(): print(n, c["repo"], c["chart"], c["version"])' "$1"
}

# An install keeps the exact chart versions it last applied (RESOLVED_FILE): a new patch inside a line
# arrived with any plan, so a TTL change could also upgrade LangSmith, whose migrations do not reverse.
# UPGRADE=1 resolves every line again into the upgrade file (versions_file), which a declined plan drops. Once
# the apply starts it is the pending file, and RESOLVED_FILE only when the apply succeeds: an apply that
# stopped part way (one tenant upgraded, the next timed out) left the old versions held, and the next make
# up moved the upgraded tenant back. A pending upgrade is carried on by the next plan. make render and make
# pins (SHAPE=module) always resolve, since they check what an upgrade would bring.
UPGRADE_FILE=""

# Beside RESOLVED_FILE, ending in .json but not .auto.tfvars.json: -var-file reads a name by its extension, and
# RESOLVED_FILE.upgrade was parsed as HCL, so every make up UPGRADE=1 stopped at its plan (aws-s, 2026-12-03);
# the auto.tfvars.json glob would load either on its own, beside the versions it replaces.
versions_file() { printf '%s.%s.json' "${RESOLVED_FILE%.auto.tfvars.json}" "$1"; }

resolve_versions() {
  local tmp source="$RESOLVED_FILE" pins
  umask 077
  mkdir -p "$(dirname "$RESOLVED_FILE")"
  rm -f "$(versions_file upgrade)"
  tmp="$(mktemp -d "$(dirname "$RESOLVED_FILE")/.versions.XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -rf -- $(printf '%q' "$tmp")" EXIT
  run datastores "package the datastores chart" package_datastores "$tmp"
  pins="$(pins_json)"
  if [[ -s "$(versions_file pending)" && "${UPGRADE:-}" != 1 && -z "${VERSIONS_FROM:-}" ]]; then
    warn "an upgrade's apply stopped part way: this plan carries it on at the versions it started, never back"
    source="$(versions_file pending)"
  fi
  if [[ "$SHAPE" == module || ! -s "$source" || "${UPGRADE:-}" == 1 || -n "${VERSIONS_FROM:-}" ]]; then
    source="$tmp/remote.json"
    resolve_chart_versions "$pins" "$tmp" "$source"
  else
    held_versions_match "$pins" "$source"
  fi
  python3 - "$source" "$tmp/name" "$tmp/resolved.json" <<'PYJSON'
import json, pathlib, sys
source, chart, output = map(pathlib.Path, sys.argv[1:])
resolved = json.loads(source.read_text())
resolved["resolved"]["charts"]["datastores"] = chart.read_text()
output.write_text(json.dumps(resolved, indent=2, sort_keys=True))
PYJSON
  # Outside tmp: install_bundle sets an EXIT trap of its own, which replaced this one and left tmp behind.
  if [[ "${UPGRADE:-}" == 1 && "$SHAPE" != module ]]; then
    UPGRADE_FILE="$(versions_file upgrade)"
    mv "$tmp/resolved.json" "$UPGRADE_FILE"
  else
    mv "$tmp/resolved.json" "$RESOLVED_FILE"
    rm -f "$(versions_file pending)"
  fi
  rm -rf -- "$tmp"
  trap - EXIT
}

# Every chart pins.yaml names, at a version inside its line, in the versions held. Holding them made an edit
# to a line (0.18 to 0.19) a silent no-op, and a chart added to pins.yaml had no version to plan with.
held_versions_match() {
  local moved
  moved="$(python3 - "$1" "$2" <<'PYJSON'
import json, sys
pins, held = json.loads(sys.argv[1]), json.load(open(sys.argv[2]))["resolved"]["charts"]
def parts(v):
    return tuple(int(x) for x in v.split("-")[0].split("+")[0].split("."))
def inside(version, line):
    if not line.startswith("~"):
        return version == line
    base = parts(line[1:])
    return parts(version)[:2] == base[:2] and parts(version) >= base
for name, chart in pins.get("charts", {}).items():
    version = held.get(name)
    if version is None or not inside(version, chart["version"]):
        print(f"{name} {chart['version']} (this install runs {version or 'none'})")
PYJSON
)" || fail "could not compare install/pins.yaml with the versions this install runs" "make up UPGRADE=1 resolves them again."
  [[ -z "$moved" ]] || fail "install/pins.yaml names a line this install does not run: ${moved//$'\n'/, }" \
    "make plan UPGRADE=1 shows the upgrade, make up UPGRADE=1 applies it; read each chart's changelog first (OPERATE.md, Changing and upgrading it)."
}

plan_install() {
  local version_args=()
  [[ -z "$UPGRADE_FILE" ]] || version_args=("-var-file=$UPGRADE_FILE")
  tf plan -input=false -out="$PLAN_FILE" "${version_args[@]+"${version_args[@]}"}" "$@"
}

# Just before the apply: from here the upgrade is pending until the apply succeeds.
begin_upgrade() {
  [[ -n "$UPGRADE_FILE" ]] || return 0
  mv "$UPGRADE_FILE" "$(versions_file pending)"
  UPGRADE_FILE="$(versions_file pending)"
}

save_upgraded_versions() {
  [[ -z "$UPGRADE_FILE" ]] || mv "$UPGRADE_FILE" "$RESOLVED_FILE"
  UPGRADE_FILE=""
}

resolve_chart_versions() {
  local pins="$1" tmp="$2" output="$3" lines="" charts name repo chart line meta version release scrape_url
  charts="$(pinned_charts "$pins")"
  while read -r name repo chart line; do
    [[ -n "${VERSIONS_FROM:-}" ]] && line="$(json_get resolved charts "$name" <"$VERSIONS_FROM")"
    meta="$(helm show chart --repo "$repo" "$chart" --version "$line" 2>/dev/null)" \
      || fail "$chart: no release of line $line in $repo" "check the line in install/pins.yaml, or the network."
    version="$(chart_field version <<<"$meta")"
    lines+="$name $version $(chart_field appVersion <<<"$meta")"$'\n'
  done <<<"$charts"

  release="$(awk '$1 == "langsmith" { print $2 }' <<<"$lines")"
  scrape_url="$(json_get observability scrape_values <<<"$pins")"
  run scrape "the chart's metrics annotations at langsmith $release" \
    curl -fsS --max-time 30 "${scrape_url//\{release\}/$release}" -o "$tmp/scrape.yaml"

  printf '%s' "$lines" | python3 -c '
import json, sys
charts, apps = {}, {}
for row in sys.stdin.read().splitlines():
    name, version, app = row.split(" ", 2)
    charts[name] = version
    if app:
        apps[name] = app
scrape = open(sys.argv[2]).read()
json.dump({"resolved": {"charts": charts, "app_versions": apps, "scrape_values": scrape}},
          open(sys.argv[1], "w"), indent=2, sort_keys=True)
' "$output" "$tmp/scrape.yaml"
}



# The datastores chart, named for its version and a digest of every file in it: a change to a template
# without a version bump still gives helm-controller a new chart URL to install.
package_datastores() {
  local out="$1" ds_version ds_digest
  [[ -d "$DATASTORES_CHART" ]] || { echo "the datastores chart is missing at $DATASTORES_CHART"; return 1; }
  ds_version="$(chart_field version <"$DATASTORES_CHART/Chart.yaml")"
  ds_digest="$(cd "$DATASTORES_CHART" && find . -type f ! -name '.DS_Store' -print0 | LC_ALL=C sort -z \
    | xargs -0 shasum -a 256 | shasum -a 256 | cut -c1-12)"
  mkdir -p "$BUILD/charts"
  helm package "$DATASTORES_CHART" -d "$out" &&
    mv "$out"/datastores-*.tgz "$BUILD/charts/datastores-$ds_version-$ds_digest.tgz" &&
    printf '%s' "$ds_version-$ds_digest" >"$out/name"
}

cmd_pins() {
  local pins name repo chart line version newest stable
  need terraform helm python3 curl
  heading "pins" "each pinned line against its live repo (install/pins.yaml)"
  pins="$(pins_json)"
  printf '  %s%-18s %-10s %-10s %s%s\n' "$DIM" "chart" "line" "resolves" "newest" "$OFF"
  # A repo that does not answer reads as none, here and below: under pipefail and set -e its failure ended
  # the listing at that chart.
  while read -r name repo chart line; do
    version="$(helm show chart --repo "$repo" "$chart" --version "$line" 2>/dev/null | chart_field version || true)"
    newest="$(helm show chart --repo "$repo" "$chart" 2>/dev/null | chart_field version || true)"
    printf '  %-18s %-10s %-10s %s\n' "$name" "$line" "${version:-${RED}none$OFF}" \
      "$([[ "$newest" == "$version" ]] && echo "$newest" || echo "$YELLOW$newest$OFF")"
  done < <(pinned_charts "$pins")
  stable="$(curl -fsS --max-time 15 -o /dev/null -w '%{redirect_url}' https://update.k3s.io/v1-release/channels/stable 2>/dev/null \
    | sed 's|.*/tag/||; s|%2B|+|' || true)"
  printf '\n  %-18s %-21s %s\n' k3s "$(json_get k3s <<<"$pins")" "stable channel ${stable:-unknown}"
  printf '\n  %sInstalled versions stay pinned until make up UPGRADE=1; a new line is an edit to install/pins.yaml.%s\n\n' "$DIM" "$OFF"
}
