#!/usr/bin/env bash

# MIT License - Copyright (c) 2026 LangChain, Inc.
# NOTICE: Actively being tested and subject to change. Not officially supported by LangChain.
# See LICENSE at the root of this repository for full license text.

# _gateway-route.sh — the /gateway HTTPRoute of the LLM Gateway. Sourced by
# deploy.sh and test-values.sh; not meant to be executed directly.
#
# Envoy ends a request after 15 s on a route that sets no timeout, and the
# chart's HTTPRoute has no field for one, so a longer model call is cut off
# mid-reply. This route carries only /gateway and turns that timeout off. The
# chart's frontend still limits these calls to 900 s.
#
# The hostname must be the one on the chart's route. Envoy matches the hostname
# before the path, so a route without it is never used. An install without a
# domain uses the Gateway IP, which only deploy.sh knows, so the route is
# applied there and not by Terraform.

# _gateway_route <name> <namespace> <hostname> <gateway> <gateway namespace> <service> <path>
_gateway_route() {
  cat <<YAML
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: "$1"
  namespace: "$2"
spec:
  parentRefs:
    - name: "$4"
      namespace: "$5"
  hostnames:
    - "$3"
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: "$7"
      backendRefs:
        - name: "$6"
          port: 80
      timeouts:
        request: 0s
YAML
}

# _gateway_route_sync <release> <namespace> <enabled> <base file> <overrides file>
# Applies the route while the LLM Gateway is on, and removes it once it is off.
# Needs _values_get from _values.sh.
_gateway_route_sync() {
  local release="$1" namespace="$2" enabled="$3" base="$4" overrides="$5"
  local name="${release}-llm-gateway" routed host gateway gateway_ns base_path

  routed=$(_values_get "$base" "$overrides" -- gateway enabled) || routed=""
  if [[ "$enabled" != "true" || "$routed" != "true" ]]; then
    if kubectl get httproute "$name" -n "$namespace" >/dev/null 2>&1; then
      kubectl delete httproute "$name" -n "$namespace"
    fi
    return
  fi

  host=$(_values_get "$base" "$overrides" -- config hostname) || host=""
  gateway=$(_values_get "$base" "$overrides" -- gateway name) || gateway=""
  gateway_ns=$(_values_get "$base" "$overrides" -- gateway namespace) || gateway_ns=""
  base_path=$(_values_get "$base" "$overrides" -- config basePath) || base_path=""
  _gateway_route "$name" "$namespace" "$host" "$gateway" "${gateway_ns:-$namespace}" \
    "${release}-frontend" "${base_path:+/$base_path}/gateway" | kubectl apply -f -
}
