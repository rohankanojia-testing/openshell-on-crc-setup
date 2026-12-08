#!/usr/bin/env bash
#
# Switches the OpenShell gateway on the current cluster from mTLS client
# authentication to OIDC, using the Keycloak installed by install-keycloak.sh.
#
#   ./configure-gateway-oidc.sh           Show what would change. Changes nothing.
#   ./configure-gateway-oidc.sh apply     Apply it. Restarts the gateway.
#   ./configure-gateway-oidc.sh rollback  Go back to the previous Helm revision.
#
# After "apply", clients that authenticate with the client certificate (for
# example an openshell CLI set up for mTLS) no longer work until rolled back.

set -euo pipefail

RELEASE="${OPENSHELL_RELEASE:-openshell}"
GATEWAY_NAMESPACE="${OPENSHELL_NAMESPACE:-openshell}"
CHART="${OPENSHELL_CHART:-oci://quay.io/ai-openshell/charts/openshell}"
CA_CONFIGMAP="openshell-oidc-ca"
VALUES="$(cd "$(dirname "$0")" && pwd)/gateway-oidc-values.yaml"
ACTION="${1:-preview}"

for tool in oc helm jq diff; do
  command -v "$tool" >/dev/null || { echo "error: $tool is required" >&2; exit 1; }
done

# Stay on the chart version that is installed: this script changes values only.
CHART_VERSION="$(helm -n "$GATEWAY_NAMESPACE" list -f "^${RELEASE}\$" -o json | jq -r '.[0].app_version')"
[ -n "$CHART_VERSION" ] && [ "$CHART_VERSION" != "null" ] || { echo "error: release ${RELEASE} not found in ${GATEWAY_NAMESPACE}" >&2; exit 1; }

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT

# gateway_toml: reads a rendered manifest on stdin, prints the gateway's config file.
gateway_toml() {
  oc create --dry-run=client -o json -f - 2>/dev/null |
    jq -r '.items[]? // . | select(.kind == "ConfigMap" and (.data["gateway.toml"] != null)) | .data["gateway.toml"]'
}

case "$ACTION" in
  preview)
    echo "==> Release ${GATEWAY_NAMESPACE}/${RELEASE}, chart version ${CHART_VERSION} (unchanged)"
    echo "==> Values to add (${VALUES}):"
    grep -v '^\s*#' "$VALUES" | sed 's/^/    /'
    echo
    echo "==> Change to gateway.toml (- now, + after):"
    helm -n "$GATEWAY_NAMESPACE" get manifest "$RELEASE" | gateway_toml > "$workdir/now.toml"
    helm -n "$GATEWAY_NAMESPACE" upgrade "$RELEASE" "$CHART" --version "$CHART_VERSION" \
      --reuse-values -f "$VALUES" --dry-run=server -o json |
      sed -n '/^{/,$p' | jq -r .manifest | gateway_toml > "$workdir/after.toml"
    [ -s "$workdir/now.toml" ] && [ -s "$workdir/after.toml" ] || { echo "error: could not render the gateway config" >&2; exit 1; }
    diff -u "$workdir/now.toml" "$workdir/after.toml" | tail -n +3 | sed 's/^/    /' || true
    echo
    echo "Nothing was changed. Run '$0 apply' to apply."
    ;;

  apply)
    echo "==> ConfigMap ${GATEWAY_NAMESPACE}/${CA_CONFIGMAP} with the ingress CA"
    oc -n openshift-config-managed get configmap default-ingress-cert \
      -o jsonpath='{.data.ca-bundle\.crt}' > "$workdir/ca.crt"
    [ -s "$workdir/ca.crt" ] || { echo "error: could not read the ingress CA" >&2; exit 1; }
    oc -n "$GATEWAY_NAMESPACE" create configmap "$CA_CONFIGMAP" \
      --from-file=ca.crt="$workdir/ca.crt" --dry-run=client -o yaml | oc apply -f -

    echo "==> helm upgrade"
    helm -n "$GATEWAY_NAMESPACE" upgrade "$RELEASE" "$CHART" --version "$CHART_VERSION" \
      --reuse-values -f "$VALUES" --wait --timeout 5m

    echo "==> Waiting for the gateway"
    oc -n "$GATEWAY_NAMESPACE" rollout status "statefulset/${RELEASE}" --timeout=5m

    echo "==> OIDC section of the gateway's config:"
    helm -n "$GATEWAY_NAMESPACE" get manifest "$RELEASE" | gateway_toml |
      sed -n '/^\[openshell\.gateway\.oidc\]/,/^\[/p' | sed '$d' | sed 's/^/    /'
    echo "==> Warnings and errors since the restart:"
    oc -n "$GATEWAY_NAMESPACE" logs "${RELEASE}-0" --since=5m | grep -E ' (WARN|ERROR) ' | tail -20 || echo "    none"
    echo
    echo "Done. To undo: $0 rollback"
    ;;

  rollback)
    helm -n "$GATEWAY_NAMESPACE" rollback "$RELEASE" --wait --timeout 5m
    oc -n "$GATEWAY_NAMESPACE" rollout status "statefulset/${RELEASE}" --timeout=5m
    ;;

  *)
    echo "usage: $0 [preview|apply|rollback]" >&2
    exit 2
    ;;
esac
