#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd)"

APP_NAME="llm-agent-sandbox-demo"
APP_NAMESPACE="openshift-gitops"
BACKEND_NAMESPACE="llm-sandbox-demo"
SECRET_NAME="llm-api-credentials"
DEFAULT_REPOSITORY="https://github.com/bkoz/llm-agent-sandbox-demo.git"
DEFAULT_REVISION="main"
DEFAULT_MODEL="granite-3-2-8b-instruct"
DEFAULT_API_URL="https://maas-rhdp.apps.maas.redhatworkshops.io/v1"
WAIT_SECONDS="${WAIT_SECONDS:-1800}"

REPOSITORY="${REPOSITORY:-$DEFAULT_REPOSITORY}"
REVISION="${REVISION:-$DEFAULT_REVISION}"
MODEL_NAME="${MODEL_NAME:-$DEFAULT_MODEL}"
LLM_API_URL="${LLM_API_URL:-$DEFAULT_API_URL}"
secret_file=""
api_key=""

log() {
  printf '[deploy-aro] %s\n' "$*"
}

die() {
  printf '[deploy-aro] ERROR: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  if [[ -n "${secret_file:-}" ]]; then
    rm -f "$secret_file"
  fi
  unset api_key || true
}
trap cleanup EXIT

usage() {
  cat <<'HELP'
Usage:
  bash scripts/deploy-aro-gitops.sh

Bootstraps OpenShift GitOps, OSC/Kata peer pods, the Agent Sandbox Operator,
an OpenShift Secret, and the manual-sync Argo CD application on an isolated
disposable ARO cluster.

Optional non-secret environment overrides:
  REPOSITORY   Git repository URL
  REVISION     Git revision (default: main)
  MODEL_NAME   MaaS model (default: granite-3-2-8b-instruct)
  LLM_API_URL  MaaS API base URL (default: RHDP endpoint, ending in /v1)
  WAIT_SECONDS Timeout for readiness waits (default: 1800)

The MaaS key is always read using a hidden terminal prompt. It is never
written to Git or printed by this script.
HELP
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  usage
  exit 0
fi

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

for command_name in oc az jq; do
  require_command "$command_name"
done

[[ -d "$ROOT_DIR/bootstrap/argocd" ]] || die "Run this script from the repository checkout."
[[ "$WAIT_SECONDS" =~ ^[0-9]+$ ]] || die "WAIT_SECONDS must be an integer."

log "This deploys privileged hostPID sandbox resources and a cluster-wide SCC."
log "It is only for an isolated, disposable OpenShift cluster."
printf 'Type DEPLOY-ISOLATED-CLUSTER to continue: '
read -r confirmation
[[ "$confirmation" == "DEPLOY-ISOLATED-CLUSTER" ]] || die "Confirmation did not match; stopping."

oc whoami >/dev/null 2>&1 || die "Not logged in to OpenShift. Run oc login first."
cluster_server="$(oc whoami --show-server)"
log "OpenShift identity: $(oc whoami)"
log "OpenShift API: $cluster_server"

require_permission() {
  local verb="$1"
  local resource="$2"
  local namespace="${3:-}"
  local result
  if [[ -n "$namespace" ]]; then
    result="$(oc auth can-i "$verb" "$resource" -n "$namespace" 2>/dev/null || true)"
  else
    result="$(oc auth can-i "$verb" "$resource" 2>/dev/null || true)"
  fi
  [[ "$result" == "yes" ]] || die "Insufficient permission: $verb $resource${namespace:+ in $namespace}."
}

require_permission create namespaces
require_permission create subscriptions.operators.coreos.com openshift-operators
require_permission create clusterroles.rbac.authorization.k8s.io
require_permission create clusterrolebindings.rbac.authorization.k8s.io
require_permission create securitycontextconstraints.security.openshift.io

printf 'MaaS API base URL (include /v1) [%s]: ' "$LLM_API_URL"
read -r entered_api_url
if [[ -n "$entered_api_url" ]]; then
  LLM_API_URL="$entered_api_url"
fi
[[ "$LLM_API_URL" == https://* ]] || die "LLM_API_URL must use HTTPS."
[[ -n "$MODEL_NAME" ]] || die "MODEL_NAME cannot be empty."

cloud_conf="$(oc get configmap cloud-conf \
  -n openshift-cloud-controller-manager \
  -o jsonpath='{.data.cloud\.conf}' 2>/dev/null)" \
  || die "Could not read ARO cloud-conf ConfigMap."
[[ -n "$cloud_conf" ]] || die "ARO cloud-conf ConfigMap is empty."

subscription_id="$(printf '%s' "$cloud_conf" | jq -r '.subscriptionId // empty')"
location="$(printf '%s' "$cloud_conf" | jq -r '.location // empty')"
user_resource_group="$(printf '%s' "$cloud_conf" | jq -r '.vnetResourceGroup // empty')"
vnet_name="$(printf '%s' "$cloud_conf" | jq -r '.vnetName // empty')"
subnet_name="$(printf '%s' "$cloud_conf" | jq -r '.subnetName // empty')"
cluster_resource_group="$(printf '%s' "$cloud_conf" | jq -r '.resourceGroup // empty')"
nsg_name="$(printf '%s' "$cloud_conf" | jq -r '.securityGroupName // empty')"

for value_name in subscription_id location user_resource_group vnet_name subnet_name cluster_resource_group nsg_name; do
  [[ -n "${!value_name}" ]] || die "ARO cloud-conf is missing $value_name."
done

subscription_available="$(az account list \
  --query "[?id=='${subscription_id}'] | length(@)" -o tsv)"
[[ "$subscription_available" -gt 0 ]] \
  || die "The Azure login cannot access the ARO cluster's subscription. Run az login with an authorized account."

subnet_id="/subscriptions/${subscription_id}/resourceGroups/${user_resource_group}/providers/Microsoft.Network/virtualNetworks/${vnet_name}/subnets/${subnet_name}"
public_ip_id="/subscriptions/${subscription_id}/resourceGroups/${user_resource_group}/providers/Microsoft.Network/publicIPAddresses/peer-pod-nat-gw-ip"
nat_gateway_id="/subscriptions/${subscription_id}/resourceGroups/${user_resource_group}/providers/Microsoft.Network/natGateways/peer-pod-nat-gw"
nsg_id="/subscriptions/${subscription_id}/resourceGroups/${cluster_resource_group}/providers/Microsoft.Network/networkSecurityGroups/${nsg_name}"

current_nat_id="$(az network vnet subnet show --ids "$subnet_id" \
  --query 'natGateway.id' -o tsv 2>/dev/null || true)"
normalize_id() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

if [[ -n "$current_nat_id" && "$current_nat_id" != "None" ]] \
  && [[ "$(normalize_id "$current_nat_id")" != "$(normalize_id "$nat_gateway_id")" ]]; then
  die "The ARO subnet is attached to another NAT Gateway; refusing to replace it."
fi

if [[ -z "$current_nat_id" || "$current_nat_id" == "None" ]]; then
  log "OSC peer pods need a Standard Public IP/NAT Gateway on the ARO subnet."
  log "This changes worker-node egress and may incur ongoing Azure charges."
  printf 'Type CREATE-PEERPOD-NAT to create/attach those resources: '
  read -r nat_confirmation
  [[ "$nat_confirmation" == "CREATE-PEERPOD-NAT" ]] \
    || die "NAT confirmation did not match; stopping before Azure network changes."

  if ! az network public-ip show \
    --resource-group "$user_resource_group" \
    --name peer-pod-nat-gw-ip \
    --subscription "$subscription_id" \
    --query id -o tsv >/dev/null 2>&1; then
    az network public-ip create \
      --resource-group "$user_resource_group" \
      --name peer-pod-nat-gw-ip \
      --location "$location" \
      --sku Standard \
      --subscription "$subscription_id" \
      --output none
  fi

  if ! az network nat gateway show \
    --resource-group "$user_resource_group" \
    --name peer-pod-nat-gw \
    --subscription "$subscription_id" \
    --query id -o tsv >/dev/null 2>&1; then
    az network nat gateway create \
      --resource-group "$user_resource_group" \
      --name peer-pod-nat-gw \
      --location "$location" \
      --public-ip-addresses "$public_ip_id" \
      --subscription "$subscription_id" \
      --output none
  else
    existing_nat_ip="$(az network nat gateway show \
      --resource-group "$user_resource_group" \
      --name peer-pod-nat-gw \
      --subscription "$subscription_id" \
      --query 'publicIpAddresses[0].id' -o tsv)"
    [[ "$(normalize_id "$existing_nat_ip")" == "$(normalize_id "$public_ip_id")" ]] \
      || die "The existing peer-pod NAT Gateway uses a different Public IP; refusing to modify it."
  fi

  az network vnet subnet update \
    --ids "$subnet_id" \
    --nat-gateway "$nat_gateway_id" \
    --output none
else
  log "The expected peer-pod NAT Gateway is already attached."
fi

verified_nat_id="$(az network vnet subnet show --ids "$subnet_id" \
  --query 'natGateway.id' -o tsv)"
[[ "$(normalize_id "$verified_nat_id")" == "$(normalize_id "$nat_gateway_id")" ]] \
  || die "Could not verify the peer-pod NAT Gateway attachment."

log "Installing OpenShift GitOps and OSC Operators."
oc apply -f "$ROOT_DIR/bootstrap/argocd/operators.yaml"
wait_for_subscription() {
  local namespace="$1"
  local subscription="$2"
  local elapsed=0
  local csv=""
  local phase=""
  local plan=""

  while (( elapsed < WAIT_SECONDS )); do
    csv="$(oc get subscription "$subscription" -n "$namespace" \
      -o jsonpath='{.status.currentCSV}' 2>/dev/null || true)"
    if [[ -n "$csv" ]]; then
      phase="$(oc get csv "$csv" -n "$namespace" \
        -o jsonpath='{.status.phase}' 2>/dev/null || true)"
      if [[ "$phase" == "Succeeded" ]]; then
        log "Operator $csv is installed."
        return 0
      fi
      if [[ "$phase" == "Failed" ]]; then
        die "Operator CSV $csv failed to install."
      fi
      plan="$(oc get installplans -n "$namespace" -o json |
        jq -r --arg csv "$csv" \
          '[.items[] | select(.spec.clusterServiceVersionNames | index($csv)) | select(.spec.approved != true) | .metadata.name][0] // empty')"
      if [[ -n "$plan" ]]; then
        log "Approving InstallPlan for $csv."
        oc patch installplan "$plan" -n "$namespace" \
          --type=merge -p '{"spec":{"approved":true}}' >/dev/null
      fi
    fi
    sleep 10
    elapsed=$((elapsed + 10))
  done
  die "Timed out waiting for Subscription $subscription in $namespace."
}

wait_for_subscription openshift-operators openshift-gitops-operator
wait_for_subscription openshift-sandboxed-containers-operator openshift-sandboxed-containers-operator

oc wait --for=create argocd/openshift-gitops -n openshift-gitops --timeout=15m
oc rollout status deployment/openshift-gitops-server -n openshift-gitops --timeout=15m
oc rollout status deployment/openshift-gitops-repo-server -n openshift-gitops --timeout=15m
oc rollout status statefulset/openshift-gitops-application-controller -n openshift-gitops --timeout=15m

log "Preparing OSC peer-pod configuration."
jq -n \
  --arg location "$location" \
  --arg cluster_resource_group "$cluster_resource_group" \
  --arg subnet_id "$subnet_id" \
  --arg nsg_id "$nsg_id" \
  '{
    apiVersion: "v1",
    kind: "ConfigMap",
    metadata: {
      name: "peer-pods-cm",
      namespace: "openshift-sandboxed-containers-operator"
    },
    data: {
      CLOUD_PROVIDER: "azure",
      VXLAN_PORT: "9000",
      AZURE_INSTANCE_SIZES: "Standard_D2as_v5,Standard_D2es_v5,Standard_D4as_v5,Standard_D4es_v5,Standard_D8es_v5,Standard_D8as_v5",
      AZURE_INSTANCE_SIZE: "Standard_D4as_v5",
      AZURE_RESOURCE_GROUP: $cluster_resource_group,
      AZURE_REGION: $location,
      AZURE_SUBNET_ID: $subnet_id,
      AZURE_NSG_ID: $nsg_id,
      PROXY_TIMEOUT: "5m",
      PEERPODS_LIMIT_PER_NODE: "10",
      TAGS: "key1=value1,key2=value2",
      ROOT_VOLUME_SIZE: "20",
      AZURE_IMAGE_ID: ""
    }
  }' | oc apply -f -

worker_nodes="$(oc get nodes -l node-role.kubernetes.io/worker -o json)"
worker_count="$(printf '%s' "$worker_nodes" | jq '.items | length')"
[[ "$worker_count" -ge 2 ]] || die "OSC peer-pod setup requires at least two worker nodes."
kata_node_count="$(printf '%s' "$worker_nodes" |
  jq '[.items[] | select(.metadata.labels.workerType=="kataWorker")] | length')"
if [[ "$kata_node_count" -eq 0 ]]; then
  kata_node="$(printf '%s' "$worker_nodes" | jq -r '.items[0].metadata.name')"
  current_worker_type="$(printf '%s' "$worker_nodes" |
    jq -r --arg node "$kata_node" '.items[] | select(.metadata.name==$node) | .metadata.labels.workerType // empty')"
  [[ -z "$current_worker_type" ]] \
    || die "Selected worker already has workerType=$current_worker_type; refusing to overwrite its label."
  log "Labeling one worker for the Kata machine-config pool."
  oc label node "$kata_node" workerType=kataWorker
else
  log "Found $kata_node_count worker node(s) already labeled for Kata."
fi

oc apply -f - <<'KATA_CONFIG'
apiVersion: kataconfiguration.openshift.io/v1
kind: KataConfig
metadata:
  name: example-kataconfig
spec:
  enablePeerPods: true
  kataConfigPoolSelector:
    matchLabels:
      workerType: kataWorker
KATA_CONFIG

log "Waiting for Kata worker reconfiguration and peer-pod image creation."
oc wait --for=create machineconfigpool/kata-oc --timeout=45m
oc wait --for=condition=Updated machineconfigpool/kata-oc --timeout=45m
kata_elapsed=0
while (( kata_elapsed < WAIT_SECONDS )); do
  kata_status="$(oc get kataconfig example-kataconfig -o json |
    jq -r '[(.status.conditions[]? | select(.type=="InProgress") | .status)][0] // empty')"
  kata_degraded="$(oc get kataconfig example-kataconfig -o json |
    jq -r '[(.status.conditions[]? | select(.type=="Degraded") | .status)][0] // "False"')"
  [[ "$kata_degraded" != "True" ]] || die "KataConfig reported a degraded state."
  [[ "$kata_status" == "False" ]] && break
  sleep 10
  kata_elapsed=$((kata_elapsed + 10))
done
[[ "$kata_status" == "False" ]] || die "Timed out waiting for KataConfig completion."
oc wait --for=create runtimeclass/kata --timeout=10m
oc wait --for=create runtimeclass/kata-remote --timeout=30m

log "Installing the Agent Sandbox Operator before syncing its custom resources."
oc apply -f "$ROOT_DIR/bootstrap/argocd/agent-sandbox-operator.yaml"
wait_for_subscription agent-sandbox-system agent-sandbox-operator
for crd in \
  sandboxtemplates.extensions.agents.x-k8s.io \
  sandboxwarmpools.extensions.agents.x-k8s.io; do
  oc wait --for=condition=Established "crd/$crd" --timeout=15m
done

log "Creating app namespaces, Secret, and scoped Argo CD permissions."
for namespace in llm-sandbox-demo web-ui runc-warmpool kata-warmpool victim; do
  oc create namespace "$namespace" --dry-run=client -o yaml | oc apply -f -
done
oc apply -f "$ROOT_DIR/bootstrap/argocd/permissions.yaml"

printf 'MaaS API key (hidden input; use a newly rotated key): '
read -r -s api_key
printf '\n'
[[ -n "$api_key" ]] || die "The API key cannot be empty."
umask 077
secret_file="$(mktemp "${TMPDIR:-/tmp}/llm-api-key.XXXXXX")"
printf '%s' "$api_key" > "$secret_file"
unset api_key
oc create secret generic "$SECRET_NAME" \
  --namespace="$BACKEND_NAMESPACE" \
  --from-file=LLM_API_KEY="$secret_file" \
  --dry-run=client -o yaml | oc apply -f -
rm -f "$secret_file"
secret_file=""

log "Creating/updating the manual-sync Argo CD Application."
jq -n \
  --arg name "$APP_NAME" \
  --arg namespace "$APP_NAMESPACE" \
  --arg repository "$REPOSITORY" \
  --arg revision "$REVISION" \
  --arg model "$MODEL_NAME" \
  --arg api_url "$LLM_API_URL" \
  '{
    apiVersion: "argoproj.io/v1alpha1",
    kind: "Application",
    metadata: {
      name: $name,
      namespace: $namespace
    },
    spec: {
      project: "default",
      source: {
        repoURL: $repository,
        targetRevision: $revision,
        path: "bootstrap",
        helm: {
          parameters: [
            {name: "llm.model", value: $model},
            {name: "llm.apiUrl", value: $api_url}
          ]
        }
      },
      destination: {
        server: "https://kubernetes.default.svc",
        namespace: $namespace
      }
    }
  }' | oc apply -f -

wait_for_app_revision() {
  local elapsed=0
  local app_revision=""
  while (( elapsed < WAIT_SECONDS )); do
    app_revision="$(oc get application "$APP_NAME" -n "$APP_NAMESPACE" \
      -o jsonpath='{.status.sync.revision}' 2>/dev/null || true)"
    [[ -n "$app_revision" ]] && {
      printf '%s' "$app_revision"
      return 0
    }
    sleep 10
    elapsed=$((elapsed + 10))
  done
  die "Argo CD did not resolve a source revision."
}

previous_sync_started="$(oc get application "$APP_NAME" -n "$APP_NAMESPACE" -o json |
  jq -r '.status.operationState.startedAt // empty')"
app_revision="$(wait_for_app_revision)"
sync_patch="$(jq -n --arg revision "$app_revision" \
  '{operation:{sync:{revision:$revision,prune:false}}}')"
oc patch application "$APP_NAME" -n "$APP_NAMESPACE" \
  --type=merge -p "$sync_patch" >/dev/null

log "Waiting for the manual Argo CD sync and rollout."
app_elapsed=0
sync_started=""
while (( app_elapsed < WAIT_SECONDS )); do
  app_state="$(oc get application "$APP_NAME" -n "$APP_NAMESPACE" -o json)"
  sync_started="$(printf '%s' "$app_state" | jq -r '.status.operationState.startedAt // empty')"
  operation_phase="$(printf '%s' "$app_state" | jq -r '.status.operationState.phase // empty')"
  sync_status="$(printf '%s' "$app_state" | jq -r '.status.sync.status // empty')"
  health_status="$(printf '%s' "$app_state" | jq -r '.status.health.status // empty')"
  if [[ "$sync_started" != "$previous_sync_started" ]]; then
    case "$operation_phase" in
      Failed|Error)
        operation_message="$(printf '%s' "$app_state" | jq -r '.status.operationState.message // "unknown Argo CD sync error"')"
        die "Argo CD sync failed: $operation_message"
        ;;
      Succeeded)
        if [[ "$sync_status" == "Synced" && "$health_status" == "Healthy" ]]; then
          break
        fi
        ;;
    esac
  fi
  sleep 10
  app_elapsed=$((app_elapsed + 10))
done
[[ "$sync_status" == "Synced" && "$health_status" == "Healthy" ]] \
  || die "Timed out waiting for Argo CD to become Synced and Healthy."

# If reusing this script on an existing cluster, recreate the backend pod so it
# reads the updated Secret. Deleting the pod leaves the Deployment spec in sync.
if oc get deployment agent-backend -n "$BACKEND_NAMESPACE" >/dev/null 2>&1; then
  oc delete pod -n "$BACKEND_NAMESPACE" -l app=agent-backend --ignore-not-found=true
fi

oc rollout status deployment/agent-backend -n "$BACKEND_NAMESPACE" --timeout=15m
oc rollout status deployment/chat-ui -n web-ui --timeout=15m
oc rollout status daemonset/payment-service -n victim --timeout=15m

wait_for_warmpool() {
  local namespace="$1"
  local elapsed=0
  local ready=0
  local replicas=2
  while (( elapsed < WAIT_SECONDS )); do
    ready="$(oc get sandboxwarmpool code-sandbox-pool -n "$namespace" -o json |
      jq -r '.status.readyReplicas // 0')"
    replicas="$(oc get sandboxwarmpool code-sandbox-pool -n "$namespace" -o json |
      jq -r '.spec.replicas // 2')"
    if [[ "$ready" -ge "$replicas" ]]; then
      log "$namespace warm pool ready: $ready/$replicas."
      return 0
    fi
    sleep 10
    elapsed=$((elapsed + 10))
  done
  die "Timed out waiting for the warm pool in $namespace."
}

wait_for_route() {
  local elapsed=0
  local admitted="False"
  while (( elapsed < WAIT_SECONDS )); do
    admitted="$(oc get route chat-ui -n web-ui -o json |
      jq -r '[.status.ingress[]?.conditions[]? | select(.type=="Admitted") | .status][0] // "False"')"
    [[ "$admitted" == "True" ]] && return 0
    sleep 10
    elapsed=$((elapsed + 10))
  done
  die "Timed out waiting for the chat-ui Route to be admitted."
}

wait_for_route
wait_for_warmpool runc-warmpool
wait_for_warmpool kata-warmpool

route_host="$(oc get route chat-ui -n web-ui -o jsonpath='{.spec.host}')"
log "Deployment complete. Chat UI: https://$route_host"
log "Argo CD remains on manual sync with pruning disabled."
