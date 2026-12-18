# OpenShell on OpenShift

Scripts that install an [OpenShell](https://github.com/NVIDIA/OpenShell) gateway
on OpenShift and set it up to authenticate clients with OIDC, using a Keycloak
that the scripts also install. The setup was tested on OpenShift Local (CRC).

They were written to test the `openshell` workload kind of the
[DevWorkspace operator](https://github.com/devfile/devworkspace-operator)
([eclipse-che/che#24024](https://github.com/eclipse-che/che/issues/24024)).

This is a test setup: Keycloak runs in dev mode with an in-memory database. Do
not use it for anything that matters.

## Requirements

- An OpenShift cluster (CRC or another deployment), with `oc` logged in as a
  cluster admin
- `helm`, `jq`, `openssl`, `curl`

Tested with OpenShell chart and gateway 0.1.10, agent-sandbox v1.0.12 and
Keycloak 26.

## Step 1: Install the agent-sandbox controller and the OpenShell gateway

```bash
./install-openshell.sh
```

The script installs two things, in this order:

1. **The agent-sandbox controller** (`kubernetes-sigs/agent-sandbox`), in the
   `agent-sandbox-system` namespace. The gateway needs it to run sandboxes, and
   its chart refuses to install without it. Skipped when the
   `sandboxes.agents.x-k8s.io` CRD already exists. Set
   `AGENT_SANDBOX_VERSION=v1.0.12` to pin the tested version; the default is
   the latest release.
2. **The OpenShell gateway** (Helm chart 0.1.10), in the `openshell` namespace.
   Two chart values are overridden so that the gateway runs under OpenShift's
   default `restricted-v2` security context constraint.

It does nothing if the Helm release already exists.

Undo:

```bash
helm -n openshell uninstall openshell
oc delete -f https://github.com/kubernetes-sigs/agent-sandbox/releases/latest/download/sandbox.yaml
```

## Step 2: Install Keycloak

```bash
./install-keycloak.sh
```

Installs Keycloak in the `keycloak` namespace, behind a Route, and imports a
realm:

- realm `openshell`, with the roles `openshell-admin` and `openshell-user`
- client `devworkspace-operator`: confidential, client-credentials grant only,
  with the `openshell-admin` role and the audience `openshell-cli` in its tokens

The admin password and the client secret are generated and kept in Secrets in
the `keycloak` namespace. The script is safe to run again, and ends by
requesting a token and printing its claims.

No users are created: the realm only serves the operator's client.

Undo: `oc delete namespace keycloak`

## Step 3: Switch the gateway to OIDC

```bash
./configure-gateway-oidc.sh          # show the change only
./configure-gateway-oidc.sh apply    # apply it, restarts the gateway
```

Switches the gateway from client certificates (mTLS) to OIDC, using
`gateway-oidc-values.yaml`, and gives it the cluster's ingress CA so that it
trusts Keycloak's Route. The issuer is read from the Route, so the same setup
works with CRC's `apps-crc.testing` domain and other OpenShift ingress domains.
An `openshell` CLI set up with the client certificate stops working until the
gateway is rolled back.

Undo: `./configure-gateway-oidc.sh rollback`

## Step 4 (optional): Allow sandboxes to reach GitHub and the Claude API

OpenShell denies every outbound connection of a sandbox until a sandbox policy
allows it. `demo-policy.yaml` is an example that allows:

- Git over HTTPS from `github.com`, for the `git` programs only
- `api.anthropic.com`, for Claude Code. Claude Code calls the API from its own
  native binary (`claude.exe` in the `@anthropic-ai/claude-code` npm package),
  not from `node`. The rule matches an npm install anywhere under `/sandbox`:
  change the path to where your sandbox image has Claude Code.

Everything else stays denied. A blocked connection shows up as a `DENIED` line,
with the program and the host, in the log of the sandbox's supervisor pod
(`oc logs -n openshell -l openshell.ai/boundary-role=supervisor`).

Log the `openshell` CLI in with the operator's client, through a port-forward:

```bash
KEYCLOAK_NAMESPACE="${KEYCLOAK_NAMESPACE:-keycloak}"
OPENSHELL_NAMESPACE="${OPENSHELL_NAMESPACE:-openshell}"
REALM="${REALM:-openshell}"
export OPENSHELL_OIDC_CLIENT_SECRET=$(oc get secret -n "$KEYCLOAK_NAMESPACE" keycloak-openshell-client -o jsonpath='{.data.clientSecret}' | base64 -d)
KEYCLOAK_HOST="$(oc -n "$KEYCLOAK_NAMESPACE" get route keycloak -o jsonpath='{.spec.host}')"
export SSL_CERT_FILE="$(mktemp /tmp/openshell-ca-bundle.XXXXXX)"
oc -n openshift-config-managed get configmap default-ingress-cert -o jsonpath='{.data.ca-bundle\.crt}' > "$SSL_CERT_FILE"
mkdir -p ~/.config/openshell/gateways/openshift/mtls
oc -n "$OPENSHELL_NAMESPACE" get secret openshell-server-tls -o jsonpath='{.data.ca\.crt}' | base64 -d > ~/.config/openshell/gateways/openshift/mtls/ca.crt
chmod 600 ~/.config/openshell/gateways/openshift/mtls/ca.crt
oc port-forward -n "$OPENSHELL_NAMESPACE" svc/openshell 18080:8080 &
openshell gateway add https://127.0.0.1:18080 --name openshift \
  --oidc-issuer "https://${KEYCLOAK_HOST}/realms/${REALM}" \
  --oidc-client-id devworkspace-operator --oidc-audience openshell-cli
```

Then apply the policy to one sandbox, or to all of them:

```bash
openshell --workspace <workspace> policy set <sandbox> --policy demo-policy.yaml --wait
openshell policy set --global --yes --policy demo-policy.yaml
```

For a sandbox of the DevWorkspace operator, `<workspace>` is the DevWorkspace's
namespace and `<sandbox>` is the value of its
`controller.devfile.io/openshell-sandbox` annotation.

Only the per-sandbox form was tested. A running sandbox loads a new policy
within about a minute.

`SSL_CERT_FILE` trusts Keycloak's Route certificate, and the gateway CA is
stored in the CLI's per-gateway `mtls/ca.crt` file. Keep
`OPENSHELL_OIDC_CLIENT_SECRET` set so the CLI can refresh its client-credentials
token. If login fails with a DNS error, make sure the Keycloak Route host
resolves from your workstation. For CRC, you can add it to `/etc/hosts` with the
CRC IP address (`crc ip`).

Found while testing Claude Code in a sandbox:

- The filesystem part of the policy applies too: a program outside the listed
  directories cannot be run. The universal developer image keeps Node under
  `/home/tooling`, so `/home` had to be added to `read_only`.
- `npm install` of a scoped package needs the registry endpoint to have
  `protocol: rest`, `access: full` and `allow_encoded_slash: true`, with the
  `node` binary of the image under `binaries`.
- Claude Code also tries to send telemetry to a Datadog host. That stays
  denied, and Claude Code works without it.

The policy format has no rule that allows all hosts: `*` and top-level-domain
wildcards are rejected. Subdomain wildcards such as `*.example.com` pass
`openshell policy lint`, but were not tested on a sandbox. Wildcards in binary
paths (`*`, `**`) work.

Undo: `openshell --gateway-insecure policy delete --global` for the global
policy; a sandbox's policy goes away with the sandbox.

## Step 5 (optional): Install the OpenShell Dashboard

```bash
./install-console.sh
```

Installs the [OpenShell Dashboard](https://github.com/ai-openshell/console), a
web admin UI for the gateway, in the `openshell` namespace behind sign-in
through Keycloak. The script:

- adds a client `console` and a user `openshell-admin`, with the role
  `openshell-admin`, to the realm
- installs the dashboard's Helm chart (0.1.6) with a Route, and prints the URL
  and how to read the user's generated password

The gateway's OIDC settings are not changed. The dashboard's own guide uses the
audience `openshell-api` and client roles; the script sets the `console` client
up for the audience and realm roles this gateway already accepts.

Keycloak runs with an in-memory database, so the client and the user are lost
when its pod restarts. Run the script again to put them back; the password
stays the same.

Tested by signing in with a scripted flow and listing workspaces and sandboxes
through the dashboard's API. The pages were not checked in a browser.

Undo: `./install-console.sh uninstall`

## Next: configure the DevWorkspace operator

Configuring the operator and the test cases for the `openshell` workload kind
are described here:

https://gist.github.com/rohanKanojia/afe2a3203a709d11fccb7678ad8d90a8

Its section "Values for OpenShell and Keycloak on CRC" has the values that match
this setup. For another OpenShift domain, set the operator's issuer and trusted
CA to match the Keycloak Route and the cluster ingress CA as well.

## Notes

- Namespaces can be changed with `OPENSHELL_NAMESPACE` and `KEYCLOAK_NAMESPACE`.
  The OIDC configuration script reads the Keycloak Route and derives its issuer,
  including when `REALM` or the cluster domain changes.
- Agent Sandbox, OpenShell, Keycloak, and gateway OIDC were tested on a fresh
  OpenShift 5.0.0 nightly cluster (Kubernetes 1.36.7, OVNKubernetes), as well as
  CRC. A sandbox was created and ran a smoke command there; the sample network
  policy and optional dashboard were not tested on that non-CRC cluster.
- By default a sandbox has no outbound network access: see step 4.
