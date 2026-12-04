#!/usr/bin/env bash
set -Eeuo pipefail

APP_NAME="llm-agent-sandbox-demo"
APP_NAMESPACE="openshift-gitops"
WAIT_SECONDS="${WAIT_SECONDS:-1800}"
KATA_TIMEOUT="${KATA_TIMEOUT:-2700}"

APP_NAMESPACES=(
  llm-sandbox-demo
  web-ui
  runc-warmpool
  kata-warmpool
  victim
)

log() {
  printf '[teardown-aro] %s\n' "$*"
}

die() {
  printf '[teardown-aro] ERROR: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'HELP'
Usage:
  bash scripts/teardown-aro-gitops.sh

Removes the demo application, Kata/OSC and Agent Sandbox configuration,
deployment-installed operators and permissions, and the peer-pod Azure NAT
Gateway/Public IP. The ARO cluster, VNet, subnet, NSG, and resource groups are
not deleted.

The script prints the target cluster and Azure resources, then requires two
separate typed confirmations before making changes.
It removes the demo-owned KataConfig and Agent Sandbox CRDs after verifying
they have no remaining objects; other operator CRD definitions are retained.
It disables automatic recreation of the default OpenShift GitOps Argo CD
instance and removes its GitopsService owner before deleting that instance.

Optional environment overrides:
  WAIT_SECONDS  Timeout for namespace/operator cleanup (default: 1800)
  KATA_TIMEOUT  Timeout for Kata worker reconfiguration (default: 2700)
HELP
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  usage
  exit 0
fi
[[ "$#" -eq 0 ]] || die "Unknown argument: $1"

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

for command_name in oc az jq; do
  require_command "$command_name"
done

[[ "$WAIT_SECONDS" =~ ^[0-9]+$ && "$WAIT_SECONDS" -gt 0 ]] \
  || die "WAIT_SECONDS must be a positive integer."
[[ "$KATA_TIMEOUT" =~ ^[0-9]+$ && "$KATA_TIMEOUT" -gt 0 ]] \
  || die "KATA_TIMEOUT must be a positive integer."

normalize_id() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

is_empty_id() {
  [[ -z "$1" || "$1" == "None" || "$1" == "null" ]]
}

oc whoami >/dev/null 2>&1 || die "Not logged in to OpenShift. Run oc login first."
cluster_server="$(oc whoami --show-server)"
cluster_user="$(oc whoami)"

cloud_conf="$(oc get configmap cloud-conf \
  -n openshift-cloud-controller-manager \
  -o jsonpath='{.data.cloud\.conf}' 2>/dev/null)" \
  || die "Could not read the ARO cloud-conf ConfigMap."
[[ -n "$cloud_conf" ]] || die "ARO cloud-conf ConfigMap is empty."

subscription_id="$(printf '%s' "$cloud_conf" | jq -r '.subscriptionId // empty')"
user_resource_group="$(printf '%s' "$cloud_conf" | jq -r '.vnetResourceGroup // empty')"
vnet_name="$(printf '%s' "$cloud_conf" | jq -r '.vnetName // empty')"
subnet_name="$(printf '%s' "$cloud_conf" | jq -r '.subnetName // empty')"

for value_name in subscription_id user_resource_group vnet_name subnet_name; do
  [[ -n "${!value_name}" ]] || die "ARO cloud-conf is missing $value_name."
done

subscription_available="$(az account list \
  --query "[?id=='${subscription_id}'] | length(@)" -o tsv)" \
  || die "Could not list Azure subscriptions."
[[ "$subscription_available" -gt 0 ]] \
  || die "The Azure login cannot access the ARO cluster's subscription."

subnet_id="/subscriptions/${subscription_id}/resourceGroups/${user_resource_group}/providers/Microsoft.Network/virtualNetworks/${vnet_name}/subnets/${subnet_name}"
public_ip_id="/subscriptions/${subscription_id}/resourceGroups/${user_resource_group}/providers/Microsoft.Network/publicIPAddresses/peer-pod-nat-gw-ip"
nat_gateway_id="/subscriptions/${subscription_id}/resourceGroups/${user_resource_group}/providers/Microsoft.Network/natGateways/peer-pod-nat-gw"

subnet_json="$(az network vnet subnet show --ids "$subnet_id" -o json)" \
  || die "Could not read the ARO subnet in Azure."
current_nat_id="$(printf '%s' "$subnet_json" | jq -r '.natGateway.id // empty')"
if ! is_empty_id "$current_nat_id" \
  && [[ "$(normalize_id "$current_nat_id")" != "$(normalize_id "$nat_gateway_id")" ]]; then
  die "The ARO subnet is attached to a different NAT Gateway; refusing to modify it."
fi

nat_gateways_json="$(az network nat gateway list \
  --resource-group "$user_resource_group" \
  --subscription "$subscription_id" -o json)" \
  || die "Could not list Azure NAT Gateways in the subscription."
public_ips_json="$(az network public-ip list \
  --resource-group "$user_resource_group" \
  --subscription "$subscription_id" -o json)" \
  || die "Could not list Public IPs in the peer-pod resource group."

nat_json="$(printf '%s' "$nat_gateways_json" |
  jq -c --arg name "peer-pod-nat-gw" \
    '[.[] | select(.name == $name)][0] // empty')"
public_ip_json="$(printf '%s' "$public_ips_json" |
  jq -c --arg name "peer-pod-nat-gw-ip" \
    '[.[] | select(.name == $name)][0] // empty')"

if [[ -n "$nat_json" ]]; then
  discovered_nat_id="$(printf '%s' "$nat_json" | jq -r '.id // empty')"
  [[ "$(normalize_id "$discovered_nat_id")" == "$(normalize_id "$nat_gateway_id")" ]] \
    || die "Found a NAT Gateway with the expected name but an unexpected resource ID."
  nat_uses_expected_ip="$(printf '%s' "$nat_json" |
    jq --arg ip "$(normalize_id "$public_ip_id")" \
      'any(.publicIpAddresses[]?; ((.id // "") | ascii_downcase) == $ip)')"
  [[ "$nat_uses_expected_ip" == "true" ]] \
    || die "The peer-pod NAT Gateway does not reference the expected Public IP."

  while IFS= read -r attached_subnet_id; do
    [[ -z "$attached_subnet_id" ]] && continue
    [[ "$(normalize_id "$attached_subnet_id")" == "$(normalize_id "$subnet_id")" ]] \
      || die "The peer-pod NAT Gateway is attached to another subnet; refusing to delete it."
  done < <(printf '%s' "$nat_json" | jq -r '.subnets[]?.id // empty')
elif ! is_empty_id "$current_nat_id"; then
  die "The ARO subnet references the peer-pod NAT Gateway, but that gateway was not found."
fi

if [[ -n "$public_ip_json" ]]; then
  discovered_public_ip_id="$(printf '%s' "$public_ip_json" | jq -r '.id // empty')"
  [[ "$(normalize_id "$discovered_public_ip_id")" == "$(normalize_id "$public_ip_id")" ]] \
    || die "Found a Public IP with the expected name but an unexpected resource ID."
  ip_configuration_id="$(printf '%s' "$public_ip_json" |
    jq -r '.ipConfiguration.id // empty')"
  if ! is_empty_id "$ip_configuration_id"; then
    die "The peer-pod Public IP is associated with another Azure resource."
  fi
elif [[ -n "$nat_json" ]]; then
  die "The peer-pod NAT Gateway exists but its expected Public IP was not found."
fi

other_nat_ip_refs="$(printf '%s' "$nat_gateways_json" |
  jq --arg ip "$(normalize_id "$public_ip_id")" \
     --arg own "$(normalize_id "$nat_gateway_id")" \
     '[.[] | select(((.id // "") | ascii_downcase) != $own)
       | select(any(.publicIpAddresses[]?; ((.id // "") | ascii_downcase) == $ip))]
      | length')"
[[ "$other_nat_ip_refs" -eq 0 ]] \
  || die "Another Azure NAT Gateway also references the peer-pod Public IP."

if oc get crd applications.argoproj.io >/dev/null 2>&1; then
  applications_json="$(oc get applications.argoproj.io -A -o json)"
  other_application_count="$(printf '%s' "$applications_json" |
    jq --arg name "$APP_NAME" --arg namespace "$APP_NAMESPACE" \
      '[.items[] | select(
        .metadata.name != $name or
        .metadata.namespace != $namespace
      )] | length')"
  [[ "$other_application_count" -eq 0 ]] \
    || die "Other Argo CD Applications exist; refusing to remove the GitOps installation."
fi

for resource in applicationsets.argoproj.io appprojects.argoproj.io; do
  crd="$resource"
  if oc get crd "$crd" >/dev/null 2>&1; then
    gitops_objects_json="$(oc get "$resource" -A -o json)"
    if [[ "$resource" == "appprojects.argoproj.io" ]]; then
      external_gitops_object_count="$(printf '%s' "$gitops_objects_json" | jq '
        [.items[] | select(
          .metadata.namespace != "openshift-gitops" or
          .metadata.name != "default"
        )] | length')"
    else
      external_gitops_object_count="$(printf '%s' "$gitops_objects_json" | jq '
        [.items[] | select(.metadata.namespace != "openshift-gitops")] | length')"
    fi
    [[ "$external_gitops_object_count" -eq 0 ]] \
      || die "Other Argo CD ApplicationSets or Projects exist; refusing to remove the GitOps installation."
  fi
done

if oc get crd argocds.argoproj.io >/dev/null 2>&1; then
  argocd_instances_json="$(oc get argocd -A -o json)"
  other_argocd_count="$(printf '%s' "$argocd_instances_json" |
    jq '[.items[] | select(
      .metadata.name != "openshift-gitops" or
      .metadata.namespace != "openshift-gitops"
    )] | length')"
  [[ "$other_argocd_count" -eq 0 ]] \
    || die "Other Argo CD instances exist; refusing to remove the GitOps operator."
fi

if oc get crd kataconfigs.kataconfiguration.openshift.io >/dev/null 2>&1; then
  kataconfigs_json="$(oc get kataconfig -o json)"
  other_kataconfig_count="$(printf '%s' "$kataconfigs_json" |
    jq '[.items[] | select(.metadata.name != "example-kataconfig")] | length')"
  [[ "$other_kataconfig_count" -eq 0 ]] \
    || die "Other KataConfig resources exist; refusing to remove the OSC operator."
fi

kata_workers_json="$(oc get nodes -l workerType=kataWorker -o json)"
kata_worker_count="$(printf '%s' "$kata_workers_json" | jq '.items | length')"
[[ "$kata_worker_count" -le 1 ]] \
  || die "More than one node has workerType=kataWorker; refusing to remove labels automatically."
kata_worker=""
if [[ "$kata_worker_count" -eq 1 ]]; then
  kata_worker="$(printf '%s' "$kata_workers_json" |
    jq -r '.items[0].metadata.name')"
  [[ -n "$kata_worker" ]] || die "Could not identify the Kata worker node."
  is_worker="$(printf '%s' "$kata_workers_json" |
    jq -r 'any(.items[0].metadata.labels | keys[]; . == "node-role.kubernetes.io/worker")')"
  [[ "$is_worker" == "true" ]] \
    || die "The node labeled workerType=kataWorker is not a worker; refusing to alter it."
fi

pods_json="$(oc get pods -A -o json)"
external_kata_pod_count="$(printf '%s' "$pods_json" | jq '
  [.items[] | select(
    .spec.runtimeClassName == "kata" or
    .spec.runtimeClassName == "kata-remote"
  ) | select(
    .metadata.namespace != "llm-sandbox-demo" and
    .metadata.namespace != "web-ui" and
    .metadata.namespace != "runc-warmpool" and
    .metadata.namespace != "kata-warmpool" and
    .metadata.namespace != "victim"
  )] | length')"
[[ "$external_kata_pod_count" -eq 0 ]] \
  || die "Kata RuntimeClasses are used by pods outside the demo namespaces."

for resource in \
  sandboxtemplates.extensions.agents.x-k8s.io \
  sandboxwarmpools.extensions.agents.x-k8s.io; do
  crd="$resource"
  if oc get crd "$crd" >/dev/null 2>&1; then
    custom_resources_json="$(oc get "$resource" -A -o json)"
    external_custom_resource_count="$(printf '%s' "$custom_resources_json" | jq '
      [.items[] | select(
        .metadata.namespace != "llm-sandbox-demo" and
        .metadata.namespace != "web-ui" and
        .metadata.namespace != "runc-warmpool" and
        .metadata.namespace != "kata-warmpool" and
        .metadata.namespace != "victim"
      )] | length')"
    [[ "$external_custom_resource_count" -eq 0 ]] \
      || die "Agent Sandbox resources exist outside the demo namespaces; refusing to remove their operator."
  fi
done

for operator_namespace in \
  agent-sandbox-system \
  openshift-sandboxed-containers-operator; do
  if oc get namespace "$operator_namespace" >/dev/null 2>&1; then
    subscriptions_json="$(oc get subscriptions.operators.coreos.com \
      -n "$operator_namespace" -o json)"
    if [[ "$operator_namespace" == "agent-sandbox-system" ]]; then
      expected_subscription="agent-sandbox-operator"
    else
      expected_subscription="openshift-sandboxed-containers-operator"
    fi
    other_subscription_count="$(printf '%s' "$subscriptions_json" |
      jq --arg name "$expected_subscription" \
        '[.items[] | select(.metadata.name != $name)] | length')"
    [[ "$other_subscription_count" -eq 0 ]] \
      || die "Unexpected OLM subscriptions exist in $operator_namespace; refusing to delete the namespace."
  fi
done

gitops_csv=""
gitops_subscription_json=""
gitops_service_exists=false
if oc get crd gitopsservices.pipelines.openshift.io >/dev/null 2>&1; then
  gitops_services_json="$(oc get gitopsservice -o json)"
  other_gitops_service_count="$(printf '%s' "$gitops_services_json" |
    jq '[.items[] | select(.metadata.name != "cluster")] | length')"
  [[ "$other_gitops_service_count" -eq 0 ]] \
    || die "Other GitOpsService resources exist; refusing to remove the GitOps installation."
  gitops_service_exists="$(printf '%s' "$gitops_services_json" |
    jq 'any(.items[]; .metadata.name == "cluster")')"
fi
if oc get subscription openshift-gitops-operator \
  -n openshift-operators -o json >/dev/null 2>&1; then
  gitops_subscription_json="$(oc get subscription openshift-gitops-operator \
    -n openshift-operators -o json)"
  gitops_csv="$(printf '%s' "$gitops_subscription_json" |
    jq -r '.status.currentCSV // empty')"
fi
gitops_argocd_exists=false
if oc get crd argocds.argoproj.io >/dev/null 2>&1 \
  && oc get argocd openshift-gitops -n openshift-gitops >/dev/null 2>&1; then
  gitops_argocd_exists=true
  [[ -n "$gitops_subscription_json" ]] \
    || die "The default Argo CD instance exists but its operator Subscription is missing; refusing unsafe cleanup."
  oc get deployment openshift-gitops-operator-controller-manager \
    -n openshift-operators >/dev/null 2>&1 \
    || die "The GitOps operator controller deployment is missing; cannot safely remove the Argo CD instance."
fi
if [[ -n "$gitops_csv" ]]; then
  subscriptions_json="$(oc get subscriptions.operators.coreos.com -A -o json)"
  other_csv_subscription_count="$(printf '%s' "$subscriptions_json" |
    jq --arg csv "$gitops_csv" \
      '[.items[] | select(.status.currentCSV == $csv)
        | select(
          .metadata.name != "openshift-gitops-operator" or
          .metadata.namespace != "openshift-operators"
        )] | length')"
  [[ "$other_csv_subscription_count" -eq 0 ]] \
    || die "Another OLM subscription uses $gitops_csv; refusing to uninstall that CSV."
fi

log "OpenShift identity: $cluster_user"
log "OpenShift API: $cluster_server"
log "Azure subscription: $subscription_id"
log "ARO subnet: $subnet_id"
log "Azure NAT Gateway: $([[ -n "$nat_json" ]] && printf '%s' "$nat_gateway_id" || printf 'not found')"
log "Azure Public IP: $([[ -n "$public_ip_json" ]] && printf '%s' "$public_ip_id" || printf 'not found')"
log "The following namespaces will be deleted in full: ${APP_NAMESPACES[*]}"
log "Kata/OSC, Agent Sandbox, and OpenShift GitOps configuration/operators will be removed."
log "The ARO cluster, VNet, subnet, NSG, and resource groups will be retained."
printf 'Type TEARDOWN-ISOLATED-CLUSTER to continue: '
read -r cluster_confirmation
[[ "$cluster_confirmation" == "TEARDOWN-ISOLATED-CLUSTER" ]] \
  || die "Cluster teardown confirmation did not match; stopping."
printf 'Type DELETE-PEERPOD-NAT to detach/delete the Azure NAT resources: '
read -r azure_confirmation
[[ "$azure_confirmation" == "DELETE-PEERPOD-NAT" ]] \
  || die "Azure teardown confirmation did not match; stopping before changes."

log "Deleting the Argo CD Application."
if oc get crd applications.argoproj.io >/dev/null 2>&1; then
  oc delete application.argoproj.io "$APP_NAME" -n "$APP_NAMESPACE" \
    --ignore-not-found --wait=true --timeout="${WAIT_SECONDS}s"
fi

log "Deleting demo namespaces and all resources they contain."
for namespace in "${APP_NAMESPACES[@]}"; do
  if oc get namespace "$namespace" >/dev/null 2>&1; then
    oc delete namespace "$namespace" \
      --wait=true --timeout="${WAIT_SECONDS}s"
  fi
done

log "Removing deployment-scoped cluster permissions and SCC."
oc delete clusterrolebinding \
  llm-agent-sandbox-argocd-workload-writer \
  llm-agent-sandbox-argocd-scc-writer \
  --ignore-not-found
oc delete clusterrole \
  llm-agent-sandbox-argocd-workload-writer \
  llm-agent-sandbox-argocd-scc-writer \
  --ignore-not-found
oc delete scc sandbox-hostpid-demo --ignore-not-found

log "Removing the KataConfig and waiting for worker reconfiguration."
if oc get crd kataconfigs.kataconfiguration.openshift.io >/dev/null 2>&1; then
  oc delete kataconfig example-kataconfig --ignore-not-found \
    --wait=true --timeout="${KATA_TIMEOUT}s"
fi
if oc get machineconfigpool kata-oc >/dev/null 2>&1; then
  oc wait --for=delete machineconfigpool/kata-oc --timeout="${KATA_TIMEOUT}s"
fi
if [[ -n "$kata_worker" ]] \
  && [[ "$(oc get node "$kata_worker" -o jsonpath='{.metadata.labels.workerType}' 2>/dev/null || true)" == "kataWorker" ]]; then
  oc label node "$kata_worker" workerType-
fi

log "Removing OSC peer-pod configuration and operator."
if oc get namespace openshift-sandboxed-containers-operator >/dev/null 2>&1; then
  oc delete configmap peer-pods-cm \
    -n openshift-sandboxed-containers-operator --ignore-not-found
  oc delete namespace openshift-sandboxed-containers-operator \
    --wait=true --timeout="${WAIT_SECONDS}s"
fi
oc delete runtimeclass kata kata-remote --ignore-not-found

log "Removing the Agent Sandbox operator."
if oc get namespace agent-sandbox-system >/dev/null 2>&1; then
  oc delete namespace agent-sandbox-system \
    --wait=true --timeout="${WAIT_SECONDS}s"
fi

delete_empty_namespaced_crd() {
  local crd="$1"
  local resource="$2"
  local remaining
  if oc get crd "$crd" >/dev/null 2>&1; then
    remaining="$(oc get "$resource" -A -o json | jq '.items | length')"
    [[ "$remaining" -eq 0 ]] \
      || die "CRD $crd still has custom resources; leaving it installed."
    oc delete crd "$crd" --wait=true --timeout="${WAIT_SECONDS}s"
  fi
}

delete_empty_namespaced_crd \
  sandboxtemplates.extensions.agents.x-k8s.io \
  sandboxtemplates.extensions.agents.x-k8s.io
delete_empty_namespaced_crd \
  sandboxwarmpools.extensions.agents.x-k8s.io \
  sandboxwarmpools.extensions.agents.x-k8s.io

if oc get crd kataconfigs.kataconfiguration.openshift.io >/dev/null 2>&1; then
  remaining_kataconfigs="$(oc get kataconfig -o json | jq '.items | length')"
  [[ "$remaining_kataconfigs" -eq 0 ]] \
    || die "KataConfig resources remain; leaving the KataConfig CRD installed."
  oc delete crd kataconfigs.kataconfiguration.openshift.io \
    --wait=true --timeout="${WAIT_SECONDS}s"
fi

log "Removing the OpenShift GitOps instance and operator."
if [[ "$gitops_argocd_exists" == "true" ]]; then
  log "Disabling automatic recreation of the default Argo CD instance."
  current_gitops_env="$(oc get subscription openshift-gitops-operator \
    -n openshift-operators -o json |
    jq -c '.spec.config.env // []')"
  desired_gitops_env="$(printf '%s' "$current_gitops_env" |
    jq -c 'map(select(.name != "DISABLE_DEFAULT_ARGOCD_INSTANCE")) +
      [{"name":"DISABLE_DEFAULT_ARGOCD_INSTANCE","value":"true"}]')"
  gitops_patch="$(jq -n --argjson env "$desired_gitops_env" \
    '{spec:{config:{env:$env}}}')"
  oc patch subscription openshift-gitops-operator \
    -n openshift-operators --type=merge -p "$gitops_patch" >/dev/null
  oc rollout status deployment/openshift-gitops-operator-controller-manager \
    -n openshift-operators --timeout="${WAIT_SECONDS}s"
fi
if [[ "$gitops_service_exists" == "true" ]]; then
  log "Deleting the default GitOpsService owner to prevent Argo CD recreation."
  oc delete gitopsservice cluster --ignore-not-found \
    --wait=true --timeout="${WAIT_SECONDS}s"
fi
if [[ "$gitops_argocd_exists" == "true" ]]; then
  oc delete argocd openshift-gitops -n openshift-gitops \
    --ignore-not-found --wait=true --timeout="${WAIT_SECONDS}s"
fi
oc delete subscription openshift-gitops-operator \
  -n openshift-operators --ignore-not-found \
  --wait=true --timeout="${WAIT_SECONDS}s"
if [[ -n "$gitops_csv" ]]; then
  oc delete clusterserviceversion "$gitops_csv" -n openshift-operators \
    --ignore-not-found --wait=true --timeout="${WAIT_SECONDS}s"
fi
if oc get namespace openshift-gitops >/dev/null 2>&1; then
  oc delete namespace openshift-gitops \
    --wait=true --timeout="${WAIT_SECONDS}s"
fi

log "Detaching and deleting the peer-pod Azure NAT resources."
if ! is_empty_id "$current_nat_id"; then
  az network vnet subnet update --ids "$subnet_id" \
    --remove natGateway --output none
  subnet_json="$(az network vnet subnet show --ids "$subnet_id" -o json)"
  current_nat_id="$(printf '%s' "$subnet_json" | jq -r '.natGateway.id // empty')"
  is_empty_id "$current_nat_id" \
    || die "The expected NAT Gateway is still attached; refusing to delete it."
fi

if [[ -n "$nat_json" ]]; then
  az network nat gateway delete \
    --resource-group "$user_resource_group" \
    --name peer-pod-nat-gw \
    --subscription "$subscription_id"
fi

if [[ -n "$public_ip_json" ]]; then
  latest_nat_gateways_json="$(az network nat gateway list \
    --resource-group "$user_resource_group" \
    --subscription "$subscription_id" -o json)"
  remaining_nat_ip_refs="$(printf '%s' "$latest_nat_gateways_json" |
    jq --arg ip "$(normalize_id "$public_ip_id")" \
      '[.[] | select(any(.publicIpAddresses[]?; ((.id // "") | ascii_downcase) == $ip))]
       | length')"
  [[ "$remaining_nat_ip_refs" -eq 0 ]] \
    || die "A NAT Gateway still references the peer-pod Public IP; leaving it in place."

  latest_public_ip_json="$(az network public-ip show --ids "$public_ip_id" -o json)"
  latest_ip_configuration_id="$(printf '%s' "$latest_public_ip_json" |
    jq -r '.ipConfiguration.id // empty')"
  is_empty_id "$latest_ip_configuration_id" \
    || die "The peer-pod Public IP is associated with another resource; leaving it in place."
  az network public-ip delete \
    --resource-group "$user_resource_group" \
    --name peer-pod-nat-gw-ip \
    --subscription "$subscription_id"
fi

log "Teardown complete. The ARO cluster and its VNet/subnet were retained."
