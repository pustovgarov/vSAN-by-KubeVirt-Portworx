#!/usr/bin/env bash
# Klever Lab v1.7: staged Multus + Kube-OVN secondary networking extension.
# Run as the normal kubectl user (e.g. tron) on k8s-01; do not run through sudo.
set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE_DIR="$SCRIPT_DIR/templates"
CHART_DIR="$SCRIPT_DIR/chart-src/kube-ovn-v2"
VALUES_FILE="$TEMPLATE_DIR/kube-ovn-values.yaml"
VM_NET_FILE="$TEMPLATE_DIR/vm-net-01.yaml"
TEST_PODS_FILE="$TEMPLATE_DIR/vm-net-test-pods.yaml"
ARTIFACT_DIR="${KLEVER_NETWORK_ARTIFACT_DIR:-$HOME/klever-artifacts/networking}"
MULTUS_VERSION="v4.3.1"
KUBE_OVN_VERSION="v1.16.15"
MULTUS_MANIFEST="$ARTIFACT_DIR/multus-daemonset-thick-${MULTUS_VERSION}.yml"
MULTUS_URL="https://raw.githubusercontent.com/k8snetworkplumbingwg/multus-cni/${MULTUS_VERSION}/deployments/multus-daemonset-thick.yml"

log() { printf '[INFO] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"; }

usage() {
  cat <<USAGE
Klever Lab networking extension v1.7

Run on k8s-01 as the regular kubectl user (not via sudo).
The workflow is staged; no command runs all stages automatically.

Usage:
  $0 preflight          Read-only checks of nodes, Calico CNI and tools
  $0 multus             Back up reminder, download pinned manifest, install Multus Thick v4.3.1
  $0 kube-ovn           Label/annotate nodes and install Kube-OVN v1.16.15 (Helm Chart v2)
  $0 vm-net-01          Create VPC + private Subnet + NetworkAttachmentDefinition
  $0 verify             Verify Multus, Kube-OVN, OVS/Geneve and VM network resources
  $0 test-pods          Create two temporary cross-node smoke-test Pods
  $0 cleanup-test-pods  Delete only the two temporary smoke-test Pods
  $0 help

Important:
  - Calico remains the primary CNI; Kube-OVN is secondary (nonPrimaryCNI=true).
  - Geneve transport uses bond-cluster / 10.1.0.0/24.
  - This package does not configure Netplan, physical OVS uplinks, VLAN trunk, OpenWrt,
    NAT, or guest Internet access.
  - The vm-net-01 command creates infrastructure objects, not a VM.
USAGE
}

require_user_context() {
  [[ "$(id -u)" -ne 0 ]] || die "Run as the normal kubectl user (e.g. tron), not sudo/root."
  need kubectl
  kubectl cluster-info >/dev/null 2>&1 || die "kubectl cannot access the cluster. Run this on k8s-01 with the tron kubeconfig."
}

check_three_nodes_ready() {
  local count ready
  count="$(kubectl get nodes --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  ready="$(kubectl get nodes --no-headers 2>/dev/null | awk '$2=="Ready" {n++} END {print n+0}')"
  [[ "$count" -eq 3 && "$ready" -eq 3 ]] || die "Expected exactly 3 Ready nodes; found total=$count Ready=$ready."
}

preflight() {
  need kubectl; need helm; need curl; need awk; need grep; need ping; need modinfo
  require_user_context
  check_three_nodes_ready
  log "Nodes:"
  kubectl get nodes -o wide
  log "Existing Calico CNI config on each node must be backed up before installing Multus."
  log "For each node, run: sudo mkdir -p /var/backups/cni-before-multus-YYYYMMDD && sudo cp -a /etc/cni/net.d/. /var/backups/cni-before-multus-YYYYMMDD/"
  log "Checking Calico and CNI state:"
  kubectl get pods -n calico-system -o wide
  log "Control-plane CNI files (run this on each node if you need to inspect local host files):"
  printf 'sudo ls -lah /etc/cni/net.d/\n'
  log "Network peers (from k8s-01):"
  ping -c 2 -I bond-cluster 10.1.0.12
  ping -c 2 -I bond-cluster 10.1.0.13
  log "Preflight completed. No cluster resources were changed."
}

install_multus() {
  require_user_context
  check_three_nodes_ready
  if kubectl get daemonset kube-multus-ds -n kube-system >/dev/null 2>&1; then
    warn "kube-multus-ds already exists; refusing to reapply or mutate it. Run '$0 verify' instead."
    return 0
  fi
  mkdir -p "$ARTIFACT_DIR"
  log "Downloading Multus Thick deployment manifest ${MULTUS_VERSION}."
  curl -fL --retry 3 --retry-delay 2 "$MULTUS_URL" -o "$MULTUS_MANIFEST"
  sed -i 's|multus-cni:snapshot-thick|multus-cni:v4.3.1-thick|g' "$MULTUS_MANIFEST"
  grep -q 'multus-cni:v4.3.1-thick' "$MULTUS_MANIFEST" || die "Pinned Thick image was not found in the manifest; stop and inspect $MULTUS_MANIFEST."
  log "Server-side dry-run of Multus manifest."
  kubectl apply --dry-run=server -f "$MULTUS_MANIFEST"
  log "Applying Multus Thick manifest."
  kubectl apply -f "$MULTUS_MANIFEST"
  kubectl rollout status daemonset/kube-multus-ds -n kube-system --timeout=180s
  kubectl wait --for=condition=Established crd/network-attachment-definitions.k8s.cni.cncf.io --timeout=120s
  kubectl get pods -n kube-system -l app=multus -o wide
  log "Multus rollout and NAD CRD established. Check /opt/cni/bin/multus-shim and the init-container logs on all three nodes."
}

ensure_chart() {
  if [[ -f "$CHART_DIR/Chart.yaml" ]]; then
    local version
    version="$(awk -F': *' '$1=="version" {print $2; exit}' "$CHART_DIR/Chart.yaml")"
    [[ "$version" == "$KUBE_OVN_VERSION" ]] || die "Local chart version is '$version', expected '$KUBE_OVN_VERSION'."
    return
  fi
  need helm
  mkdir -p "$SCRIPT_DIR/chart-src"
  helm repo add kubeovn https://kubeovn.github.io/kube-ovn >/dev/null 2>&1 || true
  helm repo update
  helm pull kubeovn/kube-ovn-v2 --version "$KUBE_OVN_VERSION" --untar --untardir "$SCRIPT_DIR/chart-src"
  [[ -f "$CHART_DIR/Chart.yaml" ]] || die "Chart extraction failed: $CHART_DIR/Chart.yaml not found."
}

install_kube_ovn() {
  require_user_context
  need helm
  check_three_nodes_ready
  [[ -f "$VALUES_FILE" ]] || die "Values file not found: $VALUES_FILE"
  kubectl get daemonset kube-multus-ds -n kube-system >/dev/null 2>&1 || die "Multus DaemonSet is missing. Run '$0 multus' first."
  kubectl wait --for=condition=Established crd/network-attachment-definitions.k8s.cni.cncf.io --timeout=120s
  if helm status kube-ovn -n kube-system >/dev/null 2>&1; then
    warn "Helm release kube-ovn already exists; refusing to reinstall or upgrade automatically."
    helm status kube-ovn -n kube-system
    return 0
  fi
  log "Pinning OVN role and Geneve transport interface on all three nodes."
  kubectl label node k8s-01 k8s-02 k8s-03 kube-ovn/role=master --overwrite
  kubectl annotate node k8s-01 k8s-02 k8s-03 ovn.kubernetes.io/tunnel_interface=bond-cluster --overwrite
  ensure_chart
  log "Linting Kube-OVN Chart v${KUBE_OVN_VERSION}."
  helm lint "$CHART_DIR" -f "$VALUES_FILE"
  log "Server-side rendering check (uses Kubernetes lookup for the three labeled OVN nodes)."
  local rendered="$ARTIFACT_DIR/kube-ovn-v${KUBE_OVN_VERSION}-server-rendered.yaml"
  mkdir -p "$ARTIFACT_DIR"
  helm template kube-ovn "$CHART_DIR" --namespace kube-system -f "$VALUES_FILE" --dry-run=server > "$rendered"
  grep -q 'replicas: 3' "$rendered" || die "Server render does not show OVN Central replicas: 3. Inspect $rendered."
  grep -q -- '--non-primary-cni-mode=true' "$rendered" || die "Secondary CNI mode flag missing from rendered manifest."
  log "Installing Kube-OVN v${KUBE_OVN_VERSION}. This is the first mutating Helm install."
  helm install kube-ovn "$CHART_DIR" --namespace kube-system -f "$VALUES_FILE" --wait --timeout 15m
  kubectl rollout status daemonset/ovs-ovn -n kube-system --timeout=10m
  kubectl rollout status daemonset/kube-ovn-cni -n kube-system --timeout=10m
  kubectl rollout status deployment/ovn-central -n kube-system --timeout=10m
  kubectl rollout status deployment/kube-ovn-controller -n kube-system --timeout=10m
  log "Kube-OVN installed. Run '$0 verify' before creating VM networks."
}

create_vm_net_01() {
  require_user_context
  [[ -f "$VM_NET_FILE" ]] || die "VM network manifest not found: $VM_NET_FILE"
  kubectl get crd vpcs.kubeovn.io subnets.kubeovn.io network-attachment-definitions.k8s.cni.cncf.io >/dev/null
  kubectl apply --dry-run=server -f "$VM_NET_FILE"
  kubectl apply -f "$VM_NET_FILE"
  local ready=""
  for _ in $(seq 1 60); do
    ready="$(kubectl get subnet vm-net-01 -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
    [[ "$ready" == "True" ]] && break
    sleep 2
  done
  [[ "$ready" == "True" ]] || { kubectl describe subnet vm-net-01; die "Subnet vm-net-01 did not reach Ready=True. Review status and events."; }
  kubectl get vpcs
  kubectl get subnets
  kubectl get network-attachment-definitions -n default
  log "vm-net-01 is Ready. It is a private internal L2 segment with no outgoing NAT. No VM has been created by this command."
}

verify_networking() {
  require_user_context
  check_three_nodes_ready
  log "Helm release:"
  helm status kube-ovn -n kube-system
  log "Multus and Kube-OVN DaemonSets / Deployments:"
  kubectl get daemonsets,deployments -n kube-system | grep -E 'kube-multus|kube-ovn|ovn-central|ovs-ovn' || true
  log "Relevant Pods:"
  kubectl get pods -n kube-system -o wide | grep -E 'kube-multus|kube-ovn|ovn-central|ovs-ovn' || true
  log "VPCs and Subnets:"
  kubectl get vpcs
  kubectl get subnets
  kubectl get network-attachment-definitions -n default
  kubectl get subnet vm-net-01 -o jsonpath='Private: {.spec.private} Ready: {.status.conditions[?(@.type=="Ready")].status} NAT-outgoing: {.spec.natOutgoing}{"\n"}' 2>/dev/null || true
  log "OVS/Geneve from each local OVS Pod:"
  mapfile -t ovs_pods < <(kubectl get pods -n kube-system -o name | grep '^pod/ovs-ovn-' || true)
  [[ "${#ovs_pods[@]}" -eq 3 ]] || die "Expected 3 ovs-ovn Pods; found ${#ovs_pods[@]}."
  for pod in "${ovs_pods[@]}"; do
    printf '\n===== %s =====\n' "$pod"
    kubectl exec -n kube-system "$pod" -c openvswitch -- ovs-vsctl get Open_vSwitch . external_ids
    kubectl exec -n kube-system "$pod" -c openvswitch -- ovs-vsctl show
  done
  log "Node readiness and networking verification command completed."
}

create_test_pods() {
  require_user_context
  [[ -f "$TEST_PODS_FILE" ]] || die "Test Pod manifest not found: $TEST_PODS_FILE"
  kubectl get nad vm-net-01 -n default >/dev/null 2>&1 || die "NAD default/vm-net-01 is missing. Run '$0 vm-net-01' first."
  kubectl apply --dry-run=server -f "$TEST_PODS_FILE"
  kubectl apply -f "$TEST_PODS_FILE"
  kubectl wait --for=condition=Ready pod/vm-net-test-01 pod/vm-net-test-02 -n default --timeout=180s
  kubectl get pods vm-net-test-01 vm-net-test-02 -n default -o wide
  log "Smoke-test Pods are Ready. Confirm net1 addresses and ping in both directions; then run '$0 cleanup-test-pods'."
}

cleanup_test_pods() {
  require_user_context
  log "Deleting only the two temporary smoke-test Pods in namespace default. VPC, Subnet and NAD are kept."
  kubectl delete pod vm-net-test-01 vm-net-test-02 -n default --ignore-not-found
  for _ in $(seq 1 60); do
    local remaining=0 pod
    for pod in vm-net-test-01 vm-net-test-02; do
      if kubectl get pod "$pod" -n default >/dev/null 2>&1; then
        remaining=$((remaining + 1))
      fi
    done
    if [[ "$remaining" -eq 0 ]]; then
      log "Both temporary smoke-test Pods are absent. VPC, Subnet and NAD were not touched."
      return 0
    fi
    sleep 2
  done
  kubectl get pods -n default | grep vm-net-test || true
  die "Timed out waiting for smoke-test Pods to be deleted."
}

command="${1:-help}"
case "$command" in
  preflight) preflight ;;
  multus) install_multus ;;
  kube-ovn) install_kube_ovn ;;
  vm-net-01) create_vm_net_01 ;;
  verify) verify_networking ;;
  test-pods) create_test_pods ;;
  cleanup-test-pods) cleanup_test_pods ;;
  help|-h|--help) usage ;;
  *) usage; die "Unknown command: $command" ;;
esac
