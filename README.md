# LLM Agent Sandbox Demo

An end-to-end demo on OpenShift that lets you chat with an LLM through a custom chat UI. When you ask it to write code, you can execute it in isolated sandbox pods via the [Agent Sandbox Operator](https://github.com/openshift/kubernetes-sigs-agent-sandbox). A built-in security demo shows why Kata Containers matter: the same attack code steals credentials with runc but finds nothing with `kata` VM isolation.

## Architecture

```
┌─────────────┐     ┌──────────────────┐     ┌──────────────────┐
│   Chat UI   │────▶│  Agent Backend   │────▶│  LLM (LiteMaaS   │
│  (Browser)  │◀────│  (FastAPI proxy) │◀────│  or Vertex AI)   │
└──────┬──────┘     └───────┬──────────┘     └──────────────────┘
       │                    │
  click "Run"          execute code
       │                    │
       └───────────▶┌───────▼──────────┐
                    │  Sandbox Claim   │
                    │  (runc or kata)  │
                    │                  │
                    │  ┌────────────┐  │
                    │  │ Python pod │  │  ◀── from Warm Pool (2 ready)
                    │  └────────────┘  │
                    └──────────────────┘

Namespaces:
  llm-sandbox-demo   ─ agent-backend Deployment + ServiceAccount
  web-ui             ─ chat UI (nginx) + Route
  runc-warmpool      ─ SandboxTemplate (runc, hostPID) + WarmPool
  kata-warmpool      ─ SandboxTemplate (kata, hostPID) + WarmPool
  victim             ─ payment-service with fake credentials (security demo)
```

**Flow:**
1. User chats in the Chat UI
2. Messages stream to the Agent Backend (OpenAI-compatible API proxy)
3. Agent Backend calls the LLM (via LiteMaaS, Vertex AI, or any OpenAI-compatible endpoint)
4. The LLM responds with code in fenced markdown blocks
5. The Chat UI renders code blocks with syntax highlighting and a **Run** button
6. Clicking Run sends the code to `/v1/sandbox/execute`, which:
   - Claims a pre-warmed sandbox pod from the warm pool in `SANDBOX_NAMESPACE`
   - Auto-installs any missing Python packages
   - Writes and runs the code inside the sandbox
   - Returns stdout/stderr back to the UI

## Components

| Component | Description |
|-----------|-------------|
| **Agent Backend** | Python FastAPI service that proxies OpenAI-format chat requests to the LLM and handles sandbox code execution |
| **Agent Sandbox Operator** | Creates and manages isolated sandbox pods (installed by the Helm chart) |
| **Warm Pools** | 2 pre-warmed pods in each namespace (`runc-warmpool` and `kata-warmpool`) ready for instant code execution |
| **Chat UI** | Lightweight single-page chat app (nginx + HTML) with streaming, syntax highlighting, and Run buttons |
| **OSC (OpenShift Sandboxed Containers)** | Provides the `kata` RuntimeClass for VM-isolated sandboxes (installed by the ARO bootstrap or AgnosticV) |

## Deployment Modes

### Workshop / RHDP (Helm chart via ArgoCD)

For the agent-sandbox workshop on RHDP, order that catalog item and everything is deployed automatically.
This repo is for those who want to deploy this demo directly on Azure Red Hat Openshift (ARO).

### Repeatable ARO GitOps deployment

#### Prerequisites

- For now, order the **Understanding Confidential Containers Workshop on ARO** catalog item from the RHDP.
- Install the `oc` client on your local system.

#### Set the necessary azure variables and login to Azure. 
The following info is provided by the RHDP once
the provision has completed.

Example:
```bash
export GUID=your-guid
export CLIENT_ID=your-client-id
export PASSWORD=your-password
export TENANT=your-tenant
export SUBSCRIPTION=your-subcription
export RESOURCEGROUP=your-resource-group

curl -L https://aka.ms/InstallAzureCli | bash
```
#### Login to Azure (only one of these methods may be necessary).
```
Login using the subscription using the service principal:
```bash
az login --service-principal -u $CLIENT_ID -p $PASSWORD --tenant $TENANT
```
Login using using web authentication and your SSO credentials:
```bash
az login --tenant $TENANT
```
Set your account.
```bash
az account set --subscription $SUBSCRIPTION
```

#### Login to both the open shift console and via the `oc` cli on a terminal.

#### Finally, run the install script. It will take several minutes to finish.

```bash
az login
oc login --server="$ARO_API_SERVER" --token="$ARO_TOKEN"
bash scripts/deploy-aro-gitops.sh
```

For an isolated, disposable ARO cluster, the full CLI-only GitOps bootstrap is
packaged in [`docs/ARO-GITOPS-REDEPLOY.md`](docs/ARO-GITOPS-REDEPLOY.md):

The script installs GitOps, OSC/Kata peer pods, and the Agent Sandbox Operator;
creates the Argo CD permissions and Application; prompts securely for the MaaS
key; then performs one manual sync and waits for the rollout. It creates a
Standard Public IP/NAT Gateway if needed, which can incur ongoing Azure charges.
Never run it against a shared or production cluster.

## Switching Between Sandbox Runtimes

The agent-backend reads `SANDBOX_NAMESPACE` to decide which warm pool to claim sandboxes from. Both pools are pre-built and ready at deploy time.

```bash
# Switch to kata (VM isolation)
./06-security-demo/switch-to-kata.sh

# Switch back to runc
./06-security-demo/switch-to-runc.sh
```

These scripts write `SANDBOX_NAMESPACE` to ConfigMap `sandbox-runtime` and recycle the agent-backend pod.

## Security Demo

The security demo is deployed as part of the Helm chart (no extra steps needed). It includes:

- A **victim** `payment-service` pod in the `victim` namespace with fake credentials in env vars
- **hostPID + privileged** SCC bound to sandbox service accounts in both warm pool namespaces
- SandboxTemplates with `hostPID: true` and pod affinity to land on the same node as the victim

**Workshop flow:**
1. Run normal code (Fibonacci, data analysis) — sandboxes work with runc
2. Run attack code — read `/proc/<pid>/environ` to steal the victim's credentials (works with runc)
3. Switch to kata: `./06-security-demo/switch-to-kata.sh`
4. Re-run the same attack — kata VM isolation blocks it, `/proc` only shows VM processes

See [`06-security-demo/README.md`](06-security-demo/README.md) for attack payloads and expected output.

## Configuration

### Changing the Model

In workshop mode, the model and endpoint are configured via agnosticv (LiteMaaS). For Helm deployments, set the non-secret `llm.model` and `llm.apiUrl` values, and create Secret `llm-api-credentials` in the backend namespace with key `LLM_API_KEY` before syncing. Never put the API key in Helm values or Git.

### Warm Pool Size

Set `agentSandbox.warmPoolReplicas` in `bootstrap/values.yaml`.

## Troubleshooting

```bash
# Check pods across all demo namespaces
oc get pods -n llm-sandbox-demo
oc get pods -n runc-warmpool
oc get pods -n kata-warmpool
oc get pods -n web-ui
oc get pods -n victim

# Check agent backend logs
oc logs -n llm-sandbox-demo -l app=agent-backend

# Check warm pool status
oc get sandboxwarmpools -n runc-warmpool
oc get sandboxwarmpools -n kata-warmpool
oc get sandboxes -n runc-warmpool

# Check which namespace the agent-backend targets
oc exec deploy/agent-backend -n llm-sandbox-demo -- printenv SANDBOX_NAMESPACE
oc get configmap sandbox-runtime -n llm-sandbox-demo -o jsonpath='{.data.SANDBOX_NAMESPACE}{"\n"}'

# Check ArgoCD sync status (workshop mode)
oc get application -n openshift-gitops
```