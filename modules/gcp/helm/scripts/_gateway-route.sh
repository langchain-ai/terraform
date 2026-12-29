#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# _gateway-route.sh: the /gateway HTTPRoute of the LLM Gateway.
# Sourced by deploy.sh, uninstall.sh and test-values.sh; not meant to be executed directly.
#
# Envoy ends a request after 15 s on a route that sets no timeout, and the chart's HTTPRoute has no field for one, so a longer model call is cut off mid-reply.
# This route carries only /gateway and turns that timeout off.
#
# The hostname, listener, Service and labels come from the HTTPRoute that Helm just deployed.
# Envoy matches the hostname before the path, so a route with another hostname is never used, and one with another listener or Service would send /gateway elsewhere.
# gateway.annotations stay on the chart's route only.

# _gateway_deployment_name <template folder>
# Reads a rendered release on stdin and prints the name of the Deployment from that folder of the chart, or nothing when the release has none.
_gateway_deployment_name() {
  awk -v template="/templates/$1/deployment.yaml" '
    /^---/ { on = 0 }
    /^# Source: / && substr($0, length($0) - length(template) + 1) == template { on = 1 }
    /^[^ #]/ { top = $1 }
    on && top == "metadata:" && /^  name:/ && !done { gsub(/"/, "", $2); print $2; done = 1 }
  '
}

# _gateway_route <name>
# Reads a rendered release on stdin and prints the /gateway route for its HTTPRoute, or nothing when the release has none.
# Helm does the YAML work, as in _values.sh, so no other tool is needed.
_gateway_route() (
  set -euo pipefail
  chart=$(mktemp -d) || return 1
  trap 'rm -rf "$chart"' EXIT
  mkdir "$chart/templates" || return 1
  awk '
    function flush() { if (route && !done) { printf "%s", doc; done = 1 } doc = ""; route = 0 }
    /^---/ { flush(); next }
    { doc = doc $0 "\n" }
    /^kind: HTTPRoute *$/ { route = 1 }
    END { flush() }
  ' > "$chart/route.yaml" || return 1
  [[ -s "$chart/route.yaml" ]] || return 0
  printf 'apiVersion: v2\nname: gateway-route\nversion: 0.1.0\n' > "$chart/Chart.yaml" || return 1
  cat > "$chart/templates/route.yaml" <<'TEMPLATE'
{{- $rule := first .Values.spec.rules -}}
{{- $path := (first $rule.matches).path.value -}}
{{- $match := dict "path" (dict "type" "PathPrefix" "value" (printf "%s/gateway" (trimSuffix "/" $path))) -}}
{{- $labels := omit (.Values.metadata.labels | default dict) "helm.sh/chart" "app.kubernetes.io/managed-by" -}}
apiVersion: {{ .Values.apiVersion }}
kind: HTTPRoute
metadata:
  name: {{ .Values.gatewayRouteName | quote }}
  namespace: {{ .Values.metadata.namespace | quote }}
  labels: {{- toYaml $labels | nindent 4 }}
spec:
  parentRefs: {{- toYaml .Values.spec.parentRefs | nindent 4 }}
  {{- with .Values.spec.hostnames }}
  hostnames: {{- toYaml . | nindent 4 }}
  {{- end }}
  rules:
    - matches: {{- toYaml (list $match) | nindent 8 }}
      backendRefs: {{- toYaml $rule.backendRefs | nindent 8 }}
      timeouts:
        request: 0s
TEMPLATE
  helm template gateway-route "$chart" -f "$chart/route.yaml" --set-string "gatewayRouteName=$1"
)

# _gateway_route_delete <release> <namespace>
# Removes the route if there is one.
# A cluster without the Gateway API has none.
_gateway_route_delete() {
  local name="$1-llm-gateway" out
  if out=$(kubectl delete httproute "$name" -n "$2" --ignore-not-found 2>&1); then
    [[ -z "$out" ]] || printf '%s\n' "$out"
  elif [[ "$out" != *"doesn't have a resource type"* ]]; then
    echo "WARNING: could not check for or remove the HTTPRoute $name in namespace $2:" >&2
    printf '         %s\n' "$out" >&2
  fi
}

# _gateway_route_sync <release> <namespace>
# Applies the route when the deployed release runs the LLM Gateway, and removes it when it does not.
# Run it after the Helm upgrade.
# It reads the release and not the values files, so a failed read returns 1 and is never taken for a gateway that is off.
# Sets _gateway_deployment and _presidio_deployment to the names of those Deployments, empty when there is none.
_gateway_route_sync() {
  local release="$1" namespace="$2" manifest route=""
  _gateway_deployment=""
  _presidio_deployment=""
  manifest=$(helm get manifest "$release" -n "$namespace") || return 1
  _gateway_deployment=$(_gateway_deployment_name agent-gateway <<< "$manifest") || return 1
  _presidio_deployment=$(_gateway_deployment_name presidio-analyzer <<< "$manifest") || return 1
  if [[ -n "$_gateway_deployment" ]]; then
    route=$(_gateway_route "$release-llm-gateway" <<< "$manifest") || return 1
  fi
  if [[ -n "$route" ]]; then
    kubectl apply -f - <<< "$route"
  else
    _gateway_route_delete "$release" "$namespace"
  fi
}
