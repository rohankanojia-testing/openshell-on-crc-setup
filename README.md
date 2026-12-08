# OpenShell on CRC

Scripts that install an [OpenShell](https://github.com/NVIDIA/OpenShell) gateway
on an OpenShift Local (CRC) cluster and set it up to authenticate clients with
OIDC, using a Keycloak that the scripts also install.

They were written to test the `openshell` workload kind of the
[DevWorkspace operator](https://github.com/devfile/devworkspace-operator)
([eclipse-che/che#24024](https://github.com/eclipse-che/che/issues/24024)).

This is a test setup: Keycloak runs in dev mode with an in-memory database. Do
not use it for anything that matters.

## Requirements

- A CRC cluster, and `oc` logged in as a cluster admin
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
trusts Keycloak's Route. An `openshell` CLI set up with the client certificate
stops working until the gateway is rolled back.

Undo: `./configure-gateway-oidc.sh rollback`

## Next: configure the DevWorkspace operator

Configuring the operator and the test cases for the `openshell` workload kind
are described here:

https://gist.github.com/rohanKanojia/afe2a3203a709d11fccb7678ad8d90a8

Its section "Values for OpenShell and Keycloak on CRC" has the values that match
this setup.

## Notes

- Namespaces can be changed with `OPENSHELL_NAMESPACE` and `KEYCLOAK_NAMESPACE`.
  `gateway-oidc-values.yaml` contains the issuer URL for the default Keycloak
  namespace on CRC; change it if you change the namespace or the cluster domain.
- `install-openshell.sh` has not been run end to end on a fresh cluster yet; it
  was reconstructed from how the cluster these scripts were tested on was
  installed.
- By default the gateway gives a sandbox no outbound network access.
