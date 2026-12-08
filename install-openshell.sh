#!/usr/bin/env bash
#
# Installs the OpenShell gateway on the current OpenShift cluster (CRC), the
# way it was installed on the cluster these scripts were written against.
#
# It installs:
#   1. The agent-sandbox controller (kubernetes-sigs/agent-sandbox), which the
#      gateway's Kubernetes driver uses to run sandboxes. Namespace
#      agent-sandbox-system, CRD sandboxes.agents.x-k8s.io.
#   2. The OpenShell gateway from its Helm chart, in namespace $GATEWAY_NAMESPACE.
#
# The gateway starts with the chart's default client authentication, mTLS.
# The DevWorkspace operator needs OIDC; run the other scripts afterwards:
#
#   ./install-openshell.sh
#   ./install-keycloak.sh
#   ./configure-gateway-oidc.sh apply
#
# The script refuses to touch an existing release: a second "helm upgrade" with
# these values would drop the OIDC settings added by configure-gateway-oidc.sh.
#
# Remove:  helm -n openshell uninstall openshell && oc delete namespace openshell
#          oc delete -f <the agent-sandbox manifest URL printed below>

set -euo pipefail

RELEASE="${OPENSHELL_RELEASE:-openshell}"
GATEWAY_NAMESPACE="${OPENSHELL_NAMESPACE:-openshell}"
CHART="${OPENSHELL_CHART:-oci://quay.io/ai-openshell/charts/openshell}"
# Tested with chart and gateway 0.1.10.
CHART_VERSION="${OPENSHELL_CHART_VERSION:-0.1.10}"
# Tested with agent-sandbox v1.0.12. "latest" follows the newest release; set a
# tag such as v1.0.12 to pin it.
AGENT_SANDBOX_VERSION="${AGENT_SANDBOX_VERSION:-latest}"

for tool in oc helm; do
  command -v "$tool" >/dev/null || { echo "error: $tool is required" >&2; exit 1; }
done

if helm -n "$GATEWAY_NAMESPACE" status "$RELEASE" >/dev/null 2>&1; then
  echo "Release ${GATEWAY_NAMESPACE}/${RELEASE} already exists; nothing to do."
  echo "To change its settings use configure-gateway-oidc.sh, or uninstall it first."
  exit 0
fi

if [ "$AGENT_SANDBOX_VERSION" = "latest" ]; then
  AGENT_SANDBOX_MANIFEST="https://github.com/kubernetes-sigs/agent-sandbox/releases/latest/download/sandbox.yaml"
else
  AGENT_SANDBOX_MANIFEST="https://github.com/kubernetes-sigs/agent-sandbox/releases/download/${AGENT_SANDBOX_VERSION}/sandbox.yaml"
fi

echo "==> agent-sandbox controller (${AGENT_SANDBOX_MANIFEST})"
if oc get crd sandboxes.agents.x-k8s.io >/dev/null 2>&1; then
  echo "    CRD sandboxes.agents.x-k8s.io exists; leaving the installed controller as it is"
else
  oc apply -f "$AGENT_SANDBOX_MANIFEST"
fi
oc -n agent-sandbox-system rollout status deployment/agent-sandbox-controller --timeout=5m

echo "==> Namespace ${GATEWAY_NAMESPACE}"
oc get namespace "$GATEWAY_NAMESPACE" >/dev/null 2>&1 || oc create namespace "$GATEWAY_NAMESPACE"

echo "==> OpenShell gateway, chart ${CHART_VERSION}"
# The chart sets a fixed user and group for the gateway pod. OpenShift's
# restricted-v2 SCC assigns them per namespace and rejects fixed values, so both
# are removed. No extra SCC is granted to the gateway or to sandboxes.
helm -n "$GATEWAY_NAMESPACE" install "$RELEASE" "$CHART" --version "$CHART_VERSION" \
  --set podSecurityContext.fsGroup=null \
  --set securityContext.runAsUser=null \
  --wait --timeout 10m

oc -n "$GATEWAY_NAMESPACE" rollout status "statefulset/${RELEASE}" --timeout=5m
oc -n "$GATEWAY_NAMESPACE" get pods,svc

cat <<EOT

OpenShell is installed.

  Gateway address (in-cluster)   ${RELEASE}.${GATEWAY_NAMESPACE}.svc.cluster.local:8080
  Gateway CA                     Secret ${GATEWAY_NAMESPACE}/openshell-server-tls, key ca.crt
  Client authentication          mTLS (client certificate in Secret ${GATEWAY_NAMESPACE}/openshell-client-tls)

Next: ./install-keycloak.sh, then ./configure-gateway-oidc.sh apply
EOT
