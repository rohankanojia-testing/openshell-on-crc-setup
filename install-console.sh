#!/usr/bin/env bash
#
# Installs the OpenShell Dashboard (https://github.com/ai-openshell/console) next to
# the OpenShell gateway on CRC, behind sign-in through the Keycloak that
# install-keycloak.sh installed.
#
# It adds to the existing realm, through the Keycloak admin API:
#   - client "console": confidential, standard flow with PKCE, tokens carry the
#     gateway's audience
#   - user "openshell-admin" with the realm role openshell-admin
# and installs the dashboard's Helm chart with an OpenShift Route.
#
# The gateway's own OIDC settings are not changed: the dashboard's guide uses the
# audience "openshell-api" and client roles, this setup keeps the audience
# "openshell-cli" and realm roles that the gateway is already configured with.
#
# Keycloak here runs with an in-memory database: the client and the user are lost
# when its pod restarts. Run this script again to put them back. The generated
# secrets are kept in Secrets, so they stay the same.
#
# Usage: ./install-console.sh            install or update
#        ./install-console.sh uninstall  remove the dashboard, its client and its user
set -euo pipefail

GATEWAY_NAMESPACE="${OPENSHELL_NAMESPACE:-openshell}"
KEYCLOAK_NAMESPACE="${KEYCLOAK_NAMESPACE:-keycloak}"
REALM="${REALM:-openshell}"
AUDIENCE="${AUDIENCE:-openshell-cli}"
ADMIN_ROLE="${ADMIN_ROLE:-openshell-admin}"
USER_ROLE="${USER_ROLE:-openshell-user}"
CONSOLE_VERSION="${CONSOLE_VERSION:-0.1.6}"
CONSOLE_USER="${CONSOLE_USER:-openshell-admin}"
CA_CONFIGMAP="${CA_CONFIGMAP:-openshell-oidc-ca}"

for tool in oc jq openssl curl helm; do
  command -v "$tool" >/dev/null || { echo "error: $tool is required" >&2; exit 1; }
done

apps_domain="$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}')"
keycloak_host="$(oc -n "$KEYCLOAK_NAMESPACE" get route keycloak -o jsonpath='{.spec.host}')"
console_host="${CONSOLE_HOST:-console-${GATEWAY_NAMESPACE}.${apps_domain}}"
issuer="https://${keycloak_host}/realms/${REALM}"
admin_api="https://${keycloak_host}/admin/realms/${REALM}"

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT
oc -n openshift-config-managed get configmap default-ingress-cert \
  -o jsonpath='{.data.ca-bundle\.crt}' > "$workdir/ingress-ca.crt"

secret_value() { # NAMESPACE NAME KEY
  oc -n "$1" get secret "$2" -o "jsonpath={.data.$3}" 2>/dev/null | base64 -d 2>/dev/null || true
}

# kc METHOD PATH [JSON]: calls the Keycloak admin API of the realm.
kc() {
  local method="$1" path="$2" body="${3:-}"
  if [ -n "$body" ]; then
    curl -fsS --cacert "$workdir/ingress-ca.crt" -X "$method" "${admin_api}${path}" \
      -H "Authorization: Bearer $admin_token" -H 'Content-Type: application/json' -d "$body"
  else
    curl -fsS --cacert "$workdir/ingress-ca.crt" -X "$method" "${admin_api}${path}" \
      -H "Authorization: Bearer $admin_token"
  fi
}

printf '%s' "$(secret_value "$KEYCLOAK_NAMESPACE" keycloak-admin password)" > "$workdir/admin-password"
[ -s "$workdir/admin-password" ] || { echo "error: Secret $KEYCLOAK_NAMESPACE/keycloak-admin not found; run install-keycloak.sh first" >&2; exit 1; }
admin_token="$(curl -fsS --cacert "$workdir/ingress-ca.crt" \
  "https://${keycloak_host}/realms/master/protocol/openid-connect/token" \
  -d grant_type=password -d client_id=admin-cli -d username=admin \
  --data-urlencode "password@$workdir/admin-password" | jq -r .access_token)"

client_uuid="$(kc GET "/clients?clientId=console" | jq -r '.[0].id // empty')"
user_uuid="$(kc GET "/users?username=${CONSOLE_USER}&exact=true" | jq -r '.[0].id // empty')"

if [ "${1:-}" = "uninstall" ]; then
  helm -n "$GATEWAY_NAMESPACE" uninstall console --ignore-not-found
  oc -n "$GATEWAY_NAMESPACE" delete secret console-oidc --ignore-not-found
  [ -z "$client_uuid" ] || kc DELETE "/clients/$client_uuid"
  [ -z "$user_uuid" ] || kc DELETE "/users/$user_uuid"
  oc -n "$KEYCLOAK_NAMESPACE" delete secret keycloak-console-client keycloak-console-user --ignore-not-found
  echo "Removed the dashboard, the client console and the user $CONSOLE_USER."
  exit 0
fi

# Generated values are kept in Secrets so that a second run reuses them.
client_secret="$(secret_value "$KEYCLOAK_NAMESPACE" keycloak-console-client clientSecret)"
if [ -z "$client_secret" ]; then
  client_secret="$(openssl rand -hex 32)"
  oc -n "$KEYCLOAK_NAMESPACE" create secret generic keycloak-console-client \
    --from-literal=clientID=console --from-literal=clientSecret="$client_secret"
fi
user_password="$(secret_value "$KEYCLOAK_NAMESPACE" keycloak-console-user password)"
if [ -z "$user_password" ]; then
  user_password="$(openssl rand -hex 12)"
  oc -n "$KEYCLOAK_NAMESPACE" create secret generic keycloak-console-user \
    --from-literal=username="$CONSOLE_USER" --from-literal=password="$user_password"
fi

client_json="$(jq -n --arg secret "$client_secret" --arg host "$console_host" --arg audience "$AUDIENCE" '{
  clientId: "console",
  description: "OpenShell Dashboard: the client its auth proxy signs users in with",
  enabled: true, protocol: "openid-connect", publicClient: false, secret: $secret,
  standardFlowEnabled: true, implicitFlowEnabled: false,
  directAccessGrantsEnabled: false, serviceAccountsEnabled: false,
  redirectUris: ["https://\($host)/oauth2/callback"],
  attributes: {
    "pkce.code.challenge.method": "S256",
    "post.logout.redirect.uris": "https://\($host)/*"
  },
  protocolMappers: [{
    name: "gateway-audience", protocol: "openid-connect",
    protocolMapper: "oidc-audience-mapper",
    config: {
      "included.custom.audience": $audience,
      "access.token.claim": "true", "id.token.claim": "false"
    }
  }]
}')"
if [ -z "$client_uuid" ]; then
  kc POST /clients "$client_json" >/dev/null
  echo "Created the client console."
else
  kc PUT "/clients/$client_uuid" "$client_json" >/dev/null
  echo "Updated the client console."
fi

if [ -z "$user_uuid" ]; then
  kc POST /users "$(jq -n --arg user "$CONSOLE_USER" --arg password "$user_password" '{
    username: $user, enabled: true, emailVerified: true,
    email: "\($user)@example.com", firstName: "OpenShell", lastName: "Admin",
    credentials: [{ type: "password", value: $password, temporary: false }]
  }')" >/dev/null
  user_uuid="$(kc GET "/users?username=${CONSOLE_USER}&exact=true" | jq -r '.[0].id')"
  echo "Created the user $CONSOLE_USER."
fi
kc POST "/users/$user_uuid/role-mappings/realm" "[$(kc GET "/roles/$ADMIN_ROLE")]" >/dev/null

# The Secret the dashboard's auth proxy reads. The cookie secret is kept across runs.
cookie_secret="$(secret_value "$GATEWAY_NAMESPACE" console-oidc cookie-secret)"
[ -n "$cookie_secret" ] || cookie_secret="$(openssl rand -hex 16)"
oc -n "$GATEWAY_NAMESPACE" create secret generic console-oidc \
  --from-literal=client-secret="$client_secret" --from-literal=cookie-secret="$cookie_secret" \
  --dry-run=client -o yaml | oc apply -f -

cat > "$workdir/values.yaml" <<EOF
oidc:
  provider: keycloak-oidc
  issuer: ${issuer}
  audience: ${AUDIENCE}
  rolesClaim: realm_access.roles
  codeChallengeMethod: S256
  adminRole: ${ADMIN_ROLE}
  userRole: ${USER_ROLE}
  # Realm roles: no "client:" prefix.
  allowedRoles:
    - ${ADMIN_ROLE}
    - ${USER_ROLE}
  # The CA of the cluster's ingress, which signs the Keycloak Route's certificate.
  # configure-gateway-oidc.sh created this ConfigMap for the gateway.
  caConfigMapName: ${CA_CONFIGMAP}

openshiftRoute:
  enabled: true
  host: ${console_host}

# Let the restricted-v2 SCC assign the user and the group.
podSecurityContext: null
securityContext:
  runAsUser: null

# The CRC router runs on the host network, so its traffic does not come from the
# pods of the openshift-ingress namespace.
networkPolicy:
  ingressFrom:
    - namespaceSelector:
        matchLabels:
          policy-group.network.openshift.io/ingress: ""
EOF

helm upgrade --install console oci://quay.io/ai-openshell/charts/console \
  --version "$CONSOLE_VERSION" --namespace "$GATEWAY_NAMESPACE" -f "$workdir/values.yaml"
oc -n "$GATEWAY_NAMESPACE" rollout status deploy/console --timeout=180s

cat <<EOF

OpenShell Dashboard is installed.

  URL        https://${console_host}
  User       ${CONSOLE_USER}
  Password   oc -n ${KEYCLOAK_NAMESPACE} get secret keycloak-console-user -o jsonpath='{.data.password}' | base64 -d
EOF
