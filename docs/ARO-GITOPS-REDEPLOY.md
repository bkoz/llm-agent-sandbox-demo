# Repeatable ARO GitOps deployment

Use `scripts/deploy-aro-gitops.sh` to recreate the current Argo CD deployment
from an isolated, disposable ARO cluster without using the OpenShift console.

## What the script configures

- Installs Red Hat OpenShift GitOps and OpenShift Sandboxed Containers from OLM.
- Creates the OSC Azure peer-pod Public IP/NAT Gateway and attaches it to the
  ARO subnet, when it is not already attached.
- Configures `peer-pods-cm`, labels a worker for Kata, creates the `KataConfig`,
  and waits for the Kata machine-config pool and RuntimeClasses.
- Installs the Agent Sandbox Operator and waits for its CRDs before Argo sync.
- Creates the backend Secret from a hidden terminal prompt. The key is written
  briefly to a mode-600 temporary file, sent directly to the Kubernetes API,
  then removed. It is never placed in Helm values, Git, or script output.
- Applies narrowly scoped Argo CD workload/SCC permissions and creates the
  manual-sync Application pointing to `bootstrap/`.
- Manually syncs the app and waits for workloads, Route, and both warm pools.

The Argo Application uses the model `granite-3-2-8b-instruct` by default. The
API URL defaults to the current RHDP MaaS endpoint; override it with the
`LLM_API_URL` environment variable or at the prompt. `REPOSITORY`, `REVISION`,
and `MODEL_NAME` can also be overridden with non-secret environment variables.

The current chart's Kata warm pool selects `runtimeClassName: kata`, which runs
Kata on the labeled worker. The bootstrap also enables OSC peer pods and
provides `kata-remote`, but that remote RuntimeClass is not selected by the
current chart; the NAT setup is present for that optional remote mode. To run
warm-pool sandboxes as remote Azure VMs, change the Kata template to select
`kata-remote` and review the Azure peer-pod sizing/cost settings first.

## Prerequisites

- A **disposable, isolated** ARO cluster. The demo installs privileged,
  `hostPID` sandbox resources and a cluster-wide SCC; never use a shared or
  production cluster.
- `oc` logged in as cluster-admin.
- `az` logged in with access to the Azure subscription and permissions to
  create a Standard Public IP/NAT Gateway and update the ARO subnet.
- `jq` installed.
- A newly issued MaaS API key. Do not reuse a key shared in chat or commit it.

## Redeploy

```bash
az login
oc login --server="$ARO_API_SERVER" --token="$ARO_TOKEN"
bash scripts/deploy-aro-gitops.sh
```

The script asks for explicit confirmation before deploying privileged demo
resources and before creating/attaching the Azure NAT resources. Azure NAT
Gateway and Public IP resources can incur ongoing charges and alter worker
egress. The script deliberately does not delete or replace a different NAT
Gateway already attached to the ARO subnet.

At the MaaS API-key prompt, paste the newly issued key; input is not echoed.
The key is stored as `llm-api-credentials` in `llm-sandbox-demo`. Do not pass
the key as a command-line argument or environment variable.

## Teardown

For a full teardown of this isolated deployment, run:

```bash
bash scripts/teardown-aro-gitops.sh
```

The teardown removes the demo Application and its namespaces, Kata/OSC and
Agent Sandbox configuration, deployment-installed operators and permissions,
and the peer-pod NAT Gateway/Public IP. It does **not** delete the ARO cluster,
VNet, subnet, NSG, or resource groups. It displays the target cluster and
Azure resources and requires separate typed confirmations for cluster and
Azure changes. Use it only on the isolated cluster; each listed app namespace
is deleted in full. It refuses to remove shared Argo CD, Kata, Sandbox, or
Azure resources when it detects resources outside this deployment's scope,
including a NAT Gateway attached to another subnet. It retains other
operator-provided CRD definitions rather than deleting APIs that may be used
by unrelated resources. Before deleting the default Argo CD instance, it
disables automatic recreation and removes the default `GitopsService` owner.

## Manual sync and lifecycle

The script triggers one sync but leaves Argo CD automated sync and pruning
disabled. Later chart changes must be synced manually from Argo CD or with an
Argo CD operation. The script may be rerun to reapply prerequisites and replace
the Secret; it restarts the backend pod so it reads the updated Secret.

The cluster-local Argo permissions are described in
`bootstrap/argocd/permissions.yaml`. The chart itself remains the source of
truth for the application workloads.
