#!/usr/bin/env bash
# k8s-03 worker: prepare host, inventory disks, join kubeadm cluster.
set -Eeuo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
NODE_NAME="k8s-03"
NODE_MGMT_IP="10.0.0.13"
NODE_CLUSTER_IP="10.1.0.13"
NODE_STORAGE_IP="10.2.0.13"
# shellcheck source=lib/klever-common.sh
source "${SCRIPT_DIR}/lib/klever-common.sh"

usage() {
  cat <<USAGE
Usage: sudo $0 COMMAND
  prepare   configure OS, containerd 2.3.6, crictl 1.37.0, kubeadm/kubelet/kubectl 1.37.4
  inventory read-only NVMe/by-id/by-path inventory (no writes to disks)
  join      join 10.0.0.11:6443; prompts for short-lived kubeadm token and CA hash
USAGE
}

join_cluster() {
  require_root
  require_ubuntu_noble
  [[ -f "${LAB_BASE}/${NODE_NAME}.prepared" ]] || die "Спочатку виконайте '$0 prepare'."
  [[ ! -s /etc/kubernetes/kubelet.conf ]] || die "/etc/kubernetes/kubelet.conf already exists; refusing to join again."
  systemctl is-active --quiet containerd || die "containerd is not active."
  check_network
  log "Waiting for API server 10.0.0.11:6443"
  for _ in $(seq 1 60); do
    (echo > /dev/tcp/10.0.0.11/6443) >/dev/null 2>&1 && break
    sleep 5
  done
  (echo > /dev/tcp/10.0.0.11/6443) >/dev/null 2>&1 || die "API server 10.0.0.11:6443 is unreachable."
  local token hash
  read -r -p "Paste kubeadm token (xxxxxx.xxxxxxxxxxxxxxxx): " token
  read -r -p "Paste CA hash (sha256:...): " hash
  [[ "$token" =~ ^[a-z0-9]{6}\.[a-z0-9]{16}$ ]] || die "Token format invalid."
  [[ "$hash" =~ ^sha256:[a-f0-9]{64}$ ]] || die "CA hash format invalid."
  systemctl start kubelet
  kubeadm join 10.0.0.11:6443 \
    --token "$token" \
    --discovery-token-ca-cert-hash "$hash" \
    --cri-socket unix:///run/containerd/containerd.sock \
    --node-name "$NODE_NAME"
  systemctl is-active kubelet
  log "Join command finished. On k8s-01 verify: kubectl get nodes -o wide"
}

main() {
  require_root
  case "${1:-help}" in
    prepare) prepare_node ;;
    inventory) disk_inventory ;;
    join) join_cluster ;;
    help|-h|--help) usage ;;
    *) usage; die "Unknown command: ${1:-}" ;;
  esac
}
main "$@"
