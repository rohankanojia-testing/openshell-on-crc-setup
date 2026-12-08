#!/usr/bin/env bash
#
# Installs a development Keycloak on the current OpenShift cluster (CRC) to act
# as the OIDC issuer between the DevWorkspace operator and the OpenShell gateway.
#
# It creates, in namespace $NAMESPACE:
#   - Keycloak in dev mode (in-memory database), behind an edge-terminated Route
#   - realm  "openshell" with the roles openshell-admin and openshell-user
#   - client "devworkspace-operator": confidential, client-credentials grant only,
#     with the openshell-admin role, audience "openshell-cli" and a flat "roles" claim
#
# The script is safe to run again: generated passwords and the client secret are
# kept in Secrets and reused. Keycloak's database is not persistent; on a pod
# restart the realm is imported again from the same Secret, so the issuer, client
# and client secret stay the same (signing keys change, which the gateway picks
# up from the JWKS endpoint).
#
# This is a test setup. Do not use it for anything that matters.
#
# Usage:   ./install-keycloak.sh          (KEYCLOAK_NAMESPACE overrides the namespace)
# Remove:  oc delete namespace keycloak

set -euo pipefail

# Deliberately not read from NAMESPACE: that variable is commonly exported for
# the DevWorkspace operator's Makefile and points at the operator's namespace.
NAMESPACE="${KEYCLOAK_NAMESPACE:-keycloak}"
KEYCLOAK_IMAGE="${KEYCLOAK_IMAGE:-quay.io/keycloak/keycloak:26.8.2}"
REALM="${REALM:-openshell}"
CLIENT_ID="${CLIENT_ID:-devworkspace-operator}"
AUDIENCE="${AUDIENCE:-openshell-cli}"
ADMIN_ROLE="${ADMIN_ROLE:-openshell-admin}"
USER_ROLE="${USER_ROLE:-openshell-user}"

for tool in oc jq openssl curl; do
  command -v "$tool" >/dev/null || { echo "error: $tool is required" >&2; exit 1; }
done

APPS_DOMAIN="$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}')"
HOST="keycloak-${NAMESPACE}.${APPS_DOMAIN}"
ISSUER="https://${HOST}/realms/${REALM}"

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT
chmod 700 "$workdir"

echo "==> Namespace ${NAMESPACE}"
oc get namespace "$NAMESPACE" >/dev/null 2>&1 || oc create namespace "$NAMESPACE"

# secret_value NAME KEY: prints the value of a key of a Secret, or nothing.
secret_value() {
  oc -n "$NAMESPACE" get secret "$1" -o "jsonpath={.data.$2}" 2>/dev/null | base64 -d 2>/dev/null || true
}

echo "==> Credentials (generated once, then reused)"
admin_password="$(secret_value keycloak-admin password)"
if [ -z "$admin_password" ]; then
  admin_password="$(openssl rand -hex 16)"
  oc -n "$NAMESPACE" create secret generic keycloak-admin \
    --from-literal=username=admin --from-literal=password="$admin_password"
fi

client_secret="$(secret_value keycloak-openshell-client clientSecret)"
if [ -z "$client_secret" ]; then
  client_secret="$(openssl rand -hex 32)"
  oc -n "$NAMESPACE" create secret generic keycloak-openshell-client \
    --from-literal=clientID="$CLIENT_ID" --from-literal=clientSecret="$client_secret"
fi

echo "==> Realm definition"
jq -n \
  --arg realm "$REALM" --arg clientId "$CLIENT_ID" --arg secret "$client_secret" \
  --arg audience "$AUDIENCE" --arg adminRole "$ADMIN_ROLE" --arg userRole "$USER_ROLE" '
{
  realm: $realm,
  enabled: true,
  roles: { realm: [ { name: $adminRole }, { name: $userRole } ] },
  clients: [
    {
      clientId: $clientId,
      enabled: true,
      protocol: "openid-connect",
      publicClient: false,
      secret: $secret,
      serviceAccountsEnabled: true,
      standardFlowEnabled: false,
      implicitFlowEnabled: false,
      directAccessGrantsEnabled: false,
      protocolMappers: [
        {
          name: "openshell-audience",
          protocol: "openid-connect",
          protocolMapper: "oidc-audience-mapper",
          config: {
            "included.custom.audience": $audience,
            "access.token.claim": "true",
            "id.token.claim": "false"
          }
        },
        {
          name: "flat-realm-roles",
          protocol: "openid-connect",
          protocolMapper: "oidc-usermodel-realm-role-mapper",
          config: {
            "claim.name": "roles",
            "jsonType.label": "String",
            "multivalued": "true",
            "access.token.claim": "true",
            "id.token.claim": "false",
            "userinfo.token.claim": "false"
          }
        }
      ]
    }
  ],
  users: [
    {
      username: ("service-account-" + $clientId),
      enabled: true,
      serviceAccountClientId: $clientId,
      realmRoles: [ $adminRole ]
    }
  ]
}' > "$workdir/${REALM}-realm.json"

oc -n "$NAMESPACE" create secret generic keycloak-realm-import \
  --from-file="${REALM}-realm.json=$workdir/${REALM}-realm.json" \
  --dry-run=client -o yaml | oc apply -f - >/dev/null

echo "==> Keycloak ${KEYCLOAK_IMAGE}"
oc apply -f - <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: keycloak
  namespace: ${NAMESPACE}
  labels:
    app: keycloak
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: keycloak
  template:
    metadata:
      labels:
        app: keycloak
    spec:
      containers:
        - name: keycloak
          image: ${KEYCLOAK_IMAGE}
          args: ["start-dev", "--import-realm"]
          env:
            - name: KC_BOOTSTRAP_ADMIN_USERNAME
              valueFrom:
                secretKeyRef: { name: keycloak-admin, key: username }
            - name: KC_BOOTSTRAP_ADMIN_PASSWORD
              valueFrom:
                secretKeyRef: { name: keycloak-admin, key: password }
            - name: KC_HOSTNAME
              value: "https://${HOST}"
            - name: KC_HTTP_ENABLED
              value: "true"
            - name: KC_PROXY_HEADERS
              value: "xforwarded"
            - name: KC_HEALTH_ENABLED
              value: "true"
          ports:
            - { name: http, containerPort: 8080 }
            - { name: management, containerPort: 9000 }
          startupProbe:
            httpGet: { path: /health/started, port: management }
            periodSeconds: 5
            failureThreshold: 60
          readinessProbe:
            httpGet: { path: /health/ready, port: management }
            periodSeconds: 10
          resources:
            requests: { cpu: 250m, memory: 768Mi }
            limits: { memory: 1280Mi }
          securityContext:
            allowPrivilegeEscalation: false
            capabilities: { drop: ["ALL"] }
          volumeMounts:
            - name: realm-import
              mountPath: /opt/keycloak/data/import
              readOnly: true
      volumes:
        - name: realm-import
          secret:
            secretName: keycloak-realm-import
---
apiVersion: v1
kind: Service
metadata:
  name: keycloak
  namespace: ${NAMESPACE}
  labels:
    app: keycloak
spec:
  selector:
    app: keycloak
  ports:
    - { name: http, port: 8080, targetPort: http }
---
apiVersion: route.openshift.io/v1
kind: Route
metadata:
  name: keycloak
  namespace: ${NAMESPACE}
  labels:
    app: keycloak
spec:
  host: ${HOST}
  to:
    kind: Service
    name: keycloak
  port:
    targetPort: http
  tls:
    termination: edge
    insecureEdgeTerminationPolicy: Redirect
EOF

echo "==> Waiting for Keycloak to be ready"
oc -n "$NAMESPACE" rollout status deployment/keycloak --timeout=10m

echo "==> Verifying the issuer and the client-credentials grant"
# The Route is served with the cluster's ingress certificate.
oc -n openshift-config-managed get configmap default-ingress-cert \
  -o jsonpath='{.data.ca-bundle\.crt}' > "$workdir/ingress-ca.crt"

discovery=""
for _ in $(seq 1 30); do
  if discovery="$(curl -fsS --cacert "$workdir/ingress-ca.crt" "${ISSUER}/.well-known/openid-configuration" 2>/dev/null)"; then
    break
  fi
  sleep 5
done
[ -n "$discovery" ] || { echo "error: ${ISSUER} did not answer" >&2; exit 1; }

discovered_issuer="$(jq -r .issuer <<<"$discovery")"
token_endpoint="$(jq -r .token_endpoint <<<"$discovery")"
if [ "$discovered_issuer" != "$ISSUER" ]; then
  echo "error: Keycloak reports issuer ${discovered_issuer}, expected ${ISSUER}" >&2
  exit 1
fi

# The secret is passed from a file so that it is not on a command line.
printf '%s' "$client_secret" > "$workdir/client-secret"
access_token="$(curl -fsS --cacert "$workdir/ingress-ca.crt" "$token_endpoint" \
  --data-urlencode grant_type=client_credentials \
  --data-urlencode "client_id=${CLIENT_ID}" \
  --data-urlencode "client_secret@$workdir/client-secret" | jq -r .access_token)"
[ -n "$access_token" ] && [ "$access_token" != "null" ] || { echo "error: no access token returned" >&2; exit 1; }

payload="$(cut -d. -f2 <<<"$access_token" | tr '_-' '/+')"
while [ $(( ${#payload} % 4 )) -ne 0 ]; do payload="${payload}="; done
echo "Claims of a token issued to ${CLIENT_ID}:"
base64 -d <<<"$payload" | jq '{iss, aud, azp, roles, realm_access, expires_in_seconds: (.exp - .iat)}'

cat <<EOF

Keycloak is ready.

  Issuer URL          ${ISSUER}
  JWKS URL            $(jq -r .jwks_uri <<<"$discovery")
  Client ID           ${CLIENT_ID}
  Client secret       Secret ${NAMESPACE}/keycloak-openshell-client, key clientSecret
  Token audience      ${AUDIENCE}
  Roles claim         roles   (also realm_access.roles)
  Admin / user role   ${ADMIN_ROLE} / ${USER_ROLE}
  Issuer CA           ConfigMap openshift-config-managed/default-ingress-cert, key ca-bundle.crt
  Admin console       https://${HOST}/admin   (user admin, password in Secret ${NAMESPACE}/keycloak-admin)
EOF
