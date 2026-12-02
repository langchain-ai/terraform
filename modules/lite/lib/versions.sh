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

UPGRADE_FILE=""

resolve_versions() {
  local tmp source="$RESOLVED_FILE" pins
  umask 077
  mkdir -p "$(dirname "$RESOLVED_FILE")"
  tmp="$(mktemp -d "$(dirname "$RESOLVED_FILE")/.versions.XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -rf -- $(printf '%q' "$tmp")" EXIT
  run datastores "package the datastores chart" package_datastores "$tmp"
  if [[ ! -s "$source" || "${UPGRADE:-}" == 1 || -n "${VERSIONS_FROM:-}" ]]; then
    pins="$(pins_json)"
    source="$tmp/remote.json"
    resolve_chart_versions "$pins" "$tmp" "$source"
  fi
  python3 - "$source" "$tmp/name" "$tmp/resolved.json" <<'PYJSON'
import json, pathlib, sys
source, chart, output = map(pathlib.Path, sys.argv[1:])
resolved = json.loads(source.read_text())
resolved["resolved"]["charts"]["datastores"] = chart.read_text()
output.write_text(json.dumps(resolved, indent=2, sort_keys=True))
PYJSON
  if [[ "${UPGRADE:-}" == 1 && "$SHAPE" != module ]]; then
    UPGRADE_FILE="$tmp/resolved.json"
  else
    mv "$tmp/resolved.json" "$RESOLVED_FILE"
    rm -rf -- "$tmp"
    trap - EXIT
  fi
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

plan_install() {
  local version_args=()
  [[ -z "$UPGRADE_FILE" ]] || version_args=("-var-file=$UPGRADE_FILE")
  tf plan -input=false -out="$PLAN_FILE" "${version_args[@]+"${version_args[@]}"}" "$@"
}

save_upgraded_versions() {
  [[ -z "$UPGRADE_FILE" ]] || mv "$UPGRADE_FILE" "$RESOLVED_FILE"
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
  while read -r name repo chart line; do
    version="$(helm show chart --repo "$repo" "$chart" --version "$line" 2>/dev/null | chart_field version)"
    newest="$(helm show chart --repo "$repo" "$chart" 2>/dev/null | chart_field version)"
    printf '  %-18s %-10s %-10s %s\n' "$name" "$line" "${version:-${RED}none$OFF}" \
      "$([[ "$newest" == "$version" ]] && echo "$newest" || echo "$YELLOW$newest$OFF")"
  done < <(pinned_charts "$pins")
  stable="$(curl -fsS --max-time 15 -o /dev/null -w '%{redirect_url}' https://update.k3s.io/v1-release/channels/stable 2>/dev/null \
    | sed 's|.*/tag/||; s|%2B|+|')"
  printf '\n  %-18s %-21s %s\n' k3s "$(json_get k3s <<<"$pins")" "stable channel ${stable:-unknown}"
  printf '\n  %sInstalled versions stay pinned until make up UPGRADE=1; a new line is an edit to install/pins.yaml.%s\n\n' "$DIM" "$OFF"
}
