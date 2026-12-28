#!/usr/bin/env bash
# k8s-01: host preparation, kubeadm init, Calico, Portworx, KubeVirt, CDI, Headlamp.
# Redeploy package v1.6: Portworx live read-only disk discovery + Headlamp Basic Auth reverse proxy.
set -Eeuo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
NODE_NAME="k8s-01"
NODE_MGMT_IP="10.0.0.11"
NODE_CLUSTER_IP="10.1.0.11"
NODE_STORAGE_IP="10.2.0.11"
# shellcheck source=lib/klever-common.sh
source "${SCRIPT_DIR}/lib/klever-common.sh"

usage() {
  cat <<USAGE
Usage: sudo $0 COMMAND [ARGS]

Node preparation:
  prepare                     OS/containerd/crictl/kubeadm packages, network preflight
  inventory                   read-only NVMe/by-id/by-path inventory
  init                        kubeadm init on k8s-01; prints worker join token/hash

Cluster stages (run on k8s-01 as separate, explicit steps):
  calico                      install Calico 3.33.1 (after both workers joined)
  portworx-plan               live read-only disk scan on all nodes; generate and validate StorageCluster YAML
  portworx                    install bundled Portworx Operator 26.5.1 and generated StorageCluster (automatic disk selection + confirmations)
  kubevirt                    install KubeVirt 1.10.0, allow Compute on all 3 nodes
  cdi                         install CDI 1.67.0 and set px-cdi-scratch
  headlamp                    install Headlamp 0.46.0 behind vmadmin Basic Auth (Nginx NodePort 30080)
  headlamp-password           rotate the vmadmin Basic Auth password and restart the proxy
  status                      read-only cluster summary

Run commands one stage at a time. This script never formats or wipes disks.
USAGE
}

init_cluster() {
  require_root
  require_ubuntu_noble
  [[ -f "${LAB_BASE}/${NODE_NAME}.prepared" ]] || die "Спочатку виконайте '$0 prepare'."
  check_network
  systemctl is-active --quiet containerd || die "containerd is not active."
  [[ ! -s /etc/kubernetes/admin.conf ]] || die "/etc/kubernetes/admin.conf already exists; refusing to re-run kubeadm init."
  [[ ! -d /var/lib/etcd/member ]] || die "/var/lib/etcd/member already exists; refusing to initialize over existing etcd data."
  mkdir -p /root
  cat > /root/kubeadm-config.yaml <<'KUBEADM'
apiVersion: kubeadm.k8s.io/v1beta4
kind: InitConfiguration
localAPIEndpoint:
  advertiseAddress: 10.0.0.11
  bindPort: 6443
nodeRegistration:
  name: k8s-01
  criSocket: unix:///run/containerd/containerd.sock
  kubeletExtraArgs:
    - name: node-ip
      value: 10.0.0.11
---
apiVersion: kubeadm.k8s.io/v1beta4
kind: ClusterConfiguration
clusterName: klever-k8s-lab
kubernetesVersion: v1.37.4
controlPlaneEndpoint: 10.0.0.11:6443
networking:
  dnsDomain: cluster.local
  podSubnet: 172.20.0.0/16
  serviceSubnet: 10.96.0.0/12
apiServer:
  certSANs:
    - 10.0.0.11
---
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
cgroupDriver: systemd
failSwapOn: true
KUBEADM
  chmod 600 /root/kubeadm-config.yaml
  log "Validate kubeadm configuration"
  kubeadm config validate --config /root/kubeadm-config.yaml
  log "Pull Kubernetes 1.37.4 control-plane images"
  kubeadm config images pull --config /root/kubeadm-config.yaml
  log "Initialize single control-plane node k8s-01"
  kubeadm init --config /root/kubeadm-config.yaml

  local tron_home tron_group
  tron_home="$(getent passwd tron | cut -d: -f6)"
  [[ -n "$tron_home" && -d "$tron_home" ]] || die "User tron not found; create/use the runbook operator account before proceeding."
  tron_group="$(id -gn tron)"
  install -d -o tron -g "$tron_group" -m 0700 "${tron_home}/.kube"
  install -o tron -g "$tron_group" -m 0600 /etc/kubernetes/admin.conf "${tron_home}/.kube/config"
  export KUBECONFIG=/etc/kubernetes/admin.conf
  kubectl get nodes -o wide

  local token hash
  token="$(kubeadm token create --ttl=24h)"
  hash="$(openssl x509 -pubkey -in /etc/kubernetes/pki/ca.crt | openssl pkey -pubin -outform DER | openssl dgst -sha256 -hex | awk '{print $NF}')"
  cat > /root/kubeadm-worker-join.env <<EOF_JOIN
KUBEADM_TOKEN=${token}
KUBEADM_CA_HASH=sha256:${hash}
EOF_JOIN
  chmod 600 /root/kubeadm-worker-join.env
  cat <<EOF_JOIN_PRINT

Kubernetes control plane initialized.
On k8s-02 and k8s-03, run their corresponding script with command 'join'.
The worker script will prompt for:
  TOKEN: ${token}
  CA HASH: sha256:${hash}

Token TTL: 24 hours. Generate a fresh token/hash later with:
  sudo kubeadm token create --ttl=24h
  sudo openssl x509 -pubkey -in /etc/kubernetes/pki/ca.crt | openssl pkey -pubin -outform DER | openssl dgst -sha256 -hex
EOF_JOIN_PRINT
}

install_calico() {
  require_root
  require_kubectl_admin
  wait_for_nodes_registered 3
  local dir="${LAB_BASE}/calico-3.33.1"
  mkdir -p "$dir"
  log "Download pinned Calico 3.33.1 manifests"
  curl -fL "https://raw.githubusercontent.com/projectcalico/calico/v3.33.1/manifests/v3_projectcalico_org.yaml" -o "${dir}/v3_projectcalico_org.yaml"
  curl -fL "https://raw.githubusercontent.com/projectcalico/calico/v3.33.1/manifests/tigera-operator.yaml" -o "${dir}/tigera-operator.yaml"
  kubectl apply --server-side --force-conflicts -f "${dir}/v3_projectcalico_org.yaml"
  kubectl apply --server-side --force-conflicts -f "${dir}/tigera-operator.yaml"
  kubectl rollout status deployment/tigera-operator -n tigera-operator --timeout=300s
  cat > "${dir}/calico-installation.yaml" <<'CALICO'
apiVersion: operator.tigera.io/v1
kind: Installation
metadata:
  name: default
spec:
  calicoNetwork:
    bgp: Disabled
    nodeAddressAutodetectionV4:
      interface: bond-cluster
    ipPools:
      - cidr: 172.20.0.0/16
        encapsulation: VXLAN
        natOutgoing: Enabled
        nodeSelector: all()
CALICO
  kubectl apply --dry-run=server -f "${dir}/calico-installation.yaml"
  kubectl apply -f "${dir}/calico-installation.yaml"
  log "Calico Installation submitted. Wait for Tigera Operator reconciliation."
  # The Operator creates calico-system asynchronously. Waiting on the
  # Installation Ready condition avoids racing a premature namespace lookup.
  kubectl wait --for=condition=Ready installation/default --timeout=900s
  kubectl rollout status daemonset/calico-node -n calico-system --timeout=900s
  kubectl rollout status deployment/calico-kube-controllers -n calico-system --timeout=600s
  kubectl rollout status deployment/calico-typha -n calico-system --timeout=600s
  kubectl rollout status deployment/coredns -n kube-system --timeout=600s
  kubectl wait --for=condition=Ready nodes --all --timeout=300s
  kubectl get tigerastatus
  kubectl get nodes -o wide
  kubectl get pods -A -o wide
}

PORTWORX_SPEC_GENERATED=""
PORTWORX_DISCOVERY_JSON=""

check_portworx_prerequisites() {
  wait_for_nodes_registered 3
  local ready_count calico_ready
  ready_count="$(kubectl get nodes --no-headers | awk '$2=="Ready" {n++} END{print n+0}')"
  [[ "$ready_count" -eq 3 ]] || die "All three nodes must be Ready before Portworx (Ready=${ready_count}/3)."
  calico_ready="$(kubectl get installation default -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
  [[ "$calico_ready" == "True" ]] || die "Calico Installation/default is not Ready. Complete the Calico stage first."
  local calico_status
  calico_status="$(kubectl get tigerastatus calico -o jsonpath='{.status.conditions[?(@.type=="Degraded")].status}' 2>/dev/null || true)"
  [[ "$calico_status" == "False" ]] || die "Calico tigerastatus is not confirmed Degraded=False."
}

discover_portworx_disks() (
  set -Eeuo pipefail
  require_root
  require_kubectl_admin
  local scanner_file="${SCRIPT_DIR}/lib/scan_portworx_node.py"
  local pod_template="${SCRIPT_DIR}/templates/portworx-disk-scan-pod.yaml"
  local output_file="$1"
  [[ -s "$scanner_file" ]] || die "Live Portworx scanner is missing: ${scanner_file}"
  [[ -s "$pod_template" ]] || die "Portworx scanner Pod template is missing: ${pod_template}"

  local scan_ns="portworx-disk-scan-$(date +%Y%m%d%H%M%S)-$$"
  local tmp_dir
  tmp_dir="$(mktemp -d /tmp/klever-px-scan.XXXXXX)"
  cleanup_scan() {
    kubectl delete namespace "$scan_ns" --wait=true --timeout=60s >/dev/null 2>&1 || \
      kubectl delete namespace "$scan_ns" --wait=false >/dev/null 2>&1 || true
    rm -rf "$tmp_dir"
  }
  trap cleanup_scan EXIT

  log "Create temporary namespace for read-only Portworx disk discovery"
  kubectl create namespace "$scan_ns" >/dev/null
  kubectl label namespace "$scan_ns" pod-security.kubernetes.io/enforce=privileged --overwrite >/dev/null
  kubectl create configmap px-disk-scan-script -n "$scan_ns" \
    --from-file=scan_portworx_node.py="$scanner_file" >/dev/null

  local node pod_name pod_file
  for node in k8s-01 k8s-02 k8s-03; do
    pod_name="px-disk-scan-${node}"
    pod_file="${tmp_dir}/${pod_name}.yaml"
    sed \
      -e "s/__SCAN_NAMESPACE__/${scan_ns}/g" \
      -e "s/__NODE_NAME__/${node}/g" \
      "$pod_template" > "$pod_file"
    kubectl apply -f "$pod_file" >/dev/null
  done

  log "Wait for live disk scan on k8s-01, k8s-02, and k8s-03"
  for node in k8s-01 k8s-02 k8s-03; do
    pod_name="px-disk-scan-${node}"
    local phase=""
    local attempt
    for attempt in $(seq 1 180); do
      phase="$(kubectl get pod "$pod_name" -n "$scan_ns" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
      [[ "$phase" == "Succeeded" || "$phase" == "Failed" ]] && break
      sleep 2
    done
    if [[ "$phase" != "Succeeded" ]]; then
      warn "Read-only disk scanner on ${node} ended in phase '${phase:-unknown}'; diagnostics follow."
      kubectl describe pod "$pod_name" -n "$scan_ns" || true
      kubectl logs "$pod_name" -n "$scan_ns" --all-containers=true || true
      kubectl get events -n "$scan_ns" --sort-by=.lastTimestamp | tail -30 || true
      exit 1
    fi
    kubectl logs "$pod_name" -n "$scan_ns" --all-containers=true > "${tmp_dir}/${node}.json"
  done

  python3 - "$output_file" "$tmp_dir" <<'PY'
import json, sys
from datetime import datetime, timezone
from pathlib import Path
output = Path(sys.argv[1])
tmp = Path(sys.argv[2])
nodes = {}
for node in ("k8s-01", "k8s-02", "k8s-03"):
    path = tmp / f"{node}.json"
    lines = [line.strip() for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]
    if len(lines) != 1:
        raise SystemExit(f"ERROR: expected one JSON output line from {node}; got {len(lines)}")
    try:
        data = json.loads(lines[0])
    except json.JSONDecodeError as exc:
        raise SystemExit(f"ERROR: invalid scanner JSON from {node}: {exc}")
    if data.get("node") != node:
        raise SystemExit(f"ERROR: scanner on {node} returned node={data.get('node')!r}")
    nodes[node] = data
report = {
    "schema_version": 1,
    "generated_at": datetime.now(timezone.utc).isoformat(),
    "discovery_method": "temporary Kubernetes pods with read-only host root/dev/proc/sys mounts",
    "nodes": nodes,
}
output.parent.mkdir(parents=True, exist_ok=True)
output.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
output.chmod(0o600)
print(f"Live disk discovery report: {output}")
PY
)


generate_portworx_spec() {
  require_root
  local template_file="${SCRIPT_DIR}/templates/portworx-spec-central-template.yaml"
  local output_dir="${LAB_BASE}/portworx"
  local output_file="${output_dir}/portworx-spec.generated.yaml"
  local discovery_file="${output_dir}/portworx-disks.auto-discovered.json"
  [[ -s "$template_file" ]] || die "Bundled Portworx Central template is missing: ${template_file}"
  command -v python3 >/dev/null 2>&1 || die "python3 is required for Portworx spec generation."
  python3 -c 'import yaml' >/dev/null 2>&1 || die "PyYAML is required (python3-yaml)."
  install -d -m 0750 "$output_dir"
  discover_portworx_disks "$discovery_file"
  python3 "${SCRIPT_DIR}/lib/generate_portworx_spec.py" \
    --template "$template_file" \
    --discovery-json "$discovery_file" \
    --output "$output_file"
  chmod 0644 "$output_file"
  PORTWORX_SPEC_GENERATED="$output_file"
  PORTWORX_DISCOVERY_JSON="$discovery_file"
}

validate_portworx_spec() {
  local spec_file="$1"
  python3 - "$spec_file" <<'PY'
import re, sys, yaml
p=sys.argv[1]
with open(p, encoding='utf-8') as f:
    docs=[d for d in yaml.safe_load_all(f) if d]
sc=next((d for d in docs if d.get('kind')=='StorageCluster'), None)
if not sc:
    raise SystemExit('ERROR: no kind: StorageCluster found in generated spec')
meta=sc.get('metadata', {})
if meta.get('namespace') != 'portworx':
    raise SystemExit('ERROR: StorageCluster metadata.namespace must be portworx')
annotations=meta.get('annotations', {}) or {}
required={
    'portworx.io/run-on-master':'true',
    'portworx.io/pvc-controller-port':'10261',
    'portworx.io/pvc-controller-secure-port':'10262',
}
for key,value in required.items():
    if str(annotations.get(key,'')) != value:
        raise SystemExit(f'ERROR: missing/incorrect lab annotation {key}={value}')
spec=sc.get('spec', {})
if spec.get('image') != 'docker.io/portworx/oci-monitor:3.7.2':
    raise SystemExit('ERROR: unexpected Portworx image version')
global_storage=spec.get('storage', {})
if global_storage.get('devices') != [] or global_storage.get('useAll') is not False:
    raise SystemExit('ERROR: global devices must be [] and useAll must be false')
if global_storage.get('forceUseDisks') is not False:
    raise SystemExit('ERROR: forceUseDisks must be explicitly false')
expected={'k8s-01','k8s-02','k8s-03'}
entries=spec.get('nodes', [])
actual={e.get('selector',{}).get('nodeName') for e in entries}
if actual != expected or len(entries) != 3:
    raise SystemExit(f'ERROR: expected exactly one node override for {sorted(expected)}; found {actual}')
seen=set()
pattern=re.compile(r'^/dev/disk/by-id/nvme-eui\.[0-9a-f]{32}$')
for e in entries:
    node=e['selector']['nodeName']
    storage=e.get('storage',{})
    devices=storage.get('devices')
    meta=storage.get('systemMetadataDevice')
    if not isinstance(devices,list) or len(devices) != 1:
        raise SystemExit(f'ERROR: {node} must have exactly one explicit data device')
    if not all(isinstance(d,str) and pattern.fullmatch(d) for d in devices):
        raise SystemExit(f'ERROR: {node} data device must be a stable NVMe EUI /dev/disk/by-id path')
    if not isinstance(meta,str) or not pattern.fullmatch(meta):
        raise SystemExit(f'ERROR: {node} metadata device must be a stable NVMe EUI /dev/disk/by-id path')
    if meta in devices:
        raise SystemExit(f'ERROR: {node} metadata device duplicates a data device')
    for path in [*devices, meta]:
        if path in seen:
            raise SystemExit(f'ERROR: duplicate EUI device path across nodes: {path}')
        seen.add(path)
    print(f'{node}: DATA={devices[0]} ; METADATA={meta}')
print('Generated StorageCluster passed local safety checks. Device paths came from live, read-only host discovery on all three nodes.')
PY
}

plan_portworx() {
  require_root
  require_kubectl_admin
  check_portworx_prerequisites
  generate_portworx_spec
  validate_portworx_spec "$PORTWORX_SPEC_GENERATED"
  echo
  log "Portworx plan ready. Temporary scanner namespace/pods were removed; no block devices or persistent Kubernetes resources were changed."
  echo "Generated spec: ${PORTWORX_SPEC_GENERATED}"
  echo "Live discovery report: ${PORTWORX_DISCOVERY_JSON}"
  echo "Review with: sudo less '${PORTWORX_SPEC_GENERATED}'"
}

install_portworx() {
  require_root
  require_kubectl_admin
  [[ $# -eq 0 ]] || die "Usage: $0 portworx (uses bundled Central 3.7.2 template, Operator 26.5.1 and live read-only NVMe discovery)"
  local operator_file="${SCRIPT_DIR}/templates/portworx-operator-26.5.1.yaml"
  [[ -s "$operator_file" ]] || die "Bundled Portworx Operator manifest is missing: ${operator_file}"

  plan_portworx
  local spec_file="$PORTWORX_SPEC_GENERATED"
  local approved_spec
  approved_spec="$(mktemp /tmp/klever-portworx-approved.XXXXXX.yaml)"
  cp -- "$spec_file" "$approved_spec"
  trap "rm -f -- '${approved_spec}'" EXIT
  echo
  warn "Portworx may initialize every device listed in the generated StorageCluster."
  echo "Automatically discovered role rule:"
  echo "  - Root filesystem ancestry / NVMe namespace 0x1: SYSTEM — excluded"
  echo "  - NVMe namespace 0x2: DATA"
  echo "  - NVMe namespace 0x3: PX-StoreV2 METADATA"
  echo "Live discovery report: ${PORTWORX_DISCOVERY_JSON}"
  echo "Generated StorageCluster: ${spec_file}"
  echo "The scan verified that each selected disk is unmounted, unpartitioned, has no filesystem/wipefs signature, and has a unique EUI."
  read -r -p "Type exactly CONFIRM_AUTO_DISCOVERED_DISKS to accept this automatic mapping: " confirmation
  [[ "$confirmation" == "CONFIRM_AUTO_DISCOVERED_DISKS" ]] || die "Portworx installation cancelled before any Kubernetes changes."

  log "Apply bundled Portworx Operator 26.5.1"
  kubectl apply -f "$operator_file"
  kubectl rollout status deployment/portworx-operator -n portworx --timeout=300s
  kubectl wait --for=condition=Established crd/storageclusters.core.libopenstorage.org --timeout=180s

  log "Repeat read-only NVMe discovery immediately before StorageCluster provisioning"
  generate_portworx_spec
  validate_portworx_spec "$PORTWORX_SPEC_GENERATED"
  if ! cmp -s "$approved_spec" "$PORTWORX_SPEC_GENERATED"; then
    warn "Live disk mapping changed after the first confirmation; refusing to provision. Diff follows:"
    diff -u "$approved_spec" "$PORTWORX_SPEC_GENERATED" || true
    die "NVMe mapping changed. Review the new plan and rerun portworx; no StorageCluster was applied."
  fi
  log "Live disk mapping is unchanged."
  spec_file="$PORTWORX_SPEC_GENERATED"

  log "Validate generated StorageCluster against the live CRD (server-side dry-run)"
  kubectl apply --dry-run=server -f "$spec_file"
  echo
  warn "The next action creates the StorageCluster and gives Portworx access to the six selected NVMe VMDKs."
  read -r -p "Type exactly APPLY_PORTWORX_STORAGECLUSTER to provision these devices: " confirmation2
  [[ "$confirmation2" == "APPLY_PORTWORX_STORAGECLUSTER" ]] || die "StorageCluster apply cancelled; Operator may remain installed, but storage has not been provisioned."

  kubectl apply -f "$spec_file"
  local sc_name sc_ns phase
  read -r sc_name sc_ns < <(python3 - "$spec_file" <<'PY'
import sys, yaml
x=next(d for d in yaml.safe_load_all(open(sys.argv[1], encoding='utf-8')) if d and d.get('kind')=='StorageCluster')
print(x['metadata']['name'], x['metadata'].get('namespace','default'))
PY
)
  log "Waiting for StorageCluster ${sc_ns}/${sc_name} to become Running (up to 30 minutes)"
  phase=""
  for _ in $(seq 1 180); do
    phase="$(kubectl get storagecluster "$sc_name" -n "$sc_ns" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    [[ "$phase" == "Running" ]] && break
    sleep 10
  done
  kubectl get storagecluster -n "$sc_ns" -o wide
  kubectl get pods -n "$sc_ns" -o wide
  [[ "$phase" == "Running" ]] || die "StorageCluster phase is '${phase:-unknown}', not Running. Stop here and inspect events/logs; do not re-provision disks."
}

install_kubevirt() {
  require_root
  require_kubectl_admin
  kubectl get storageclass px-rwx-block-kubevirt >/dev/null 2>&1 || die "Portworx StorageClass px-rwx-block-kubevirt not found. Complete Portworx stage first."
  local dir="${LAB_BASE}/kubevirt-1.10.0"
  mkdir -p "$dir"
  curl -fL "https://github.com/kubevirt/kubevirt/releases/download/v1.10.0/kubevirt-operator.yaml" -o "${dir}/kubevirt-operator.yaml"
  curl -fL "https://github.com/kubevirt/kubevirt/releases/download/v1.10.0/kubevirt-cr.yaml" -o "${dir}/kubevirt-cr.yaml"
  # v1.10.0 CRD exceeds client-side apply's annotation limit; keep server-side apply.
  kubectl apply --server-side -f "${dir}/kubevirt-operator.yaml"
  kubectl wait --for=condition=Established crd/kubevirts.kubevirt.io --timeout=180s
  kubectl apply --server-side -f "${dir}/kubevirt-cr.yaml"
  log "Waiting for KubeVirt Phase=Deployed"
  local phase=""
  for _ in $(seq 1 180); do
    phase="$(kubectl get kubevirt kubevirt -n kubevirt -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    [[ "$phase" == "Deployed" ]] && break
    sleep 10
  done
  [[ "$phase" == "Deployed" ]] || { kubectl get pods -n kubevirt -o wide || true; die "KubeVirt did not reach Deployed. Inspect pods before proceeding."; }
  kubectl patch kubevirt kubevirt -n kubevirt --type=merge \
    -p '{"spec":{"workloads":{"nodePlacement":{"tolerations":[{"key":"node-role.kubernetes.io/control-plane","operator":"Exists","effect":"NoSchedule"}]}}}}'
  kubectl rollout status daemonset/virt-handler -n kubevirt --timeout=600s
  curl -fL "https://github.com/kubevirt/kubevirt/releases/download/v1.10.0/virtctl-v1.10.0-linux-amd64" -o /usr/local/bin/virtctl
  chmod 0755 /usr/local/bin/virtctl
  virtctl version
  kubectl get kubevirt kubevirt -n kubevirt
  kubectl get pods -n kubevirt -o wide
}

install_cdi() {
  require_root
  require_kubectl_admin
  kubectl get storageclass px-cdi-scratch px-rwx-block-kubevirt >/dev/null 2>&1 || die "Required Portworx StorageClasses missing: px-cdi-scratch and px-rwx-block-kubevirt."
  local dir="${LAB_BASE}/cdi-1.67.0"
  mkdir -p "$dir"
  curl -fL "https://github.com/kubevirt/containerized-data-importer/releases/download/v1.67.0/cdi-operator.yaml" -o "${dir}/cdi-operator-v1.67.0.yaml"
  curl -fL "https://github.com/kubevirt/containerized-data-importer/releases/download/v1.67.0/cdi-cr.yaml" -o "${dir}/cdi-cr-v1.67.0.yaml"
  grep -q 'HonorWaitForFirstConsumer' "${dir}/cdi-cr-v1.67.0.yaml" || die "CDI 1.67.0 CR manifest does not contain HonorWaitForFirstConsumer. Review the pinned release manifest; script will not silently change feature gates."
  kubectl apply -f "${dir}/cdi-operator-v1.67.0.yaml"
  kubectl wait --for=condition=Established crd/cdis.cdi.kubevirt.io --timeout=180s
  kubectl -n cdi wait --for=condition=Available deployment/cdi-operator --timeout=300s
  kubectl apply -f "${dir}/cdi-cr-v1.67.0.yaml"
  kubectl wait --for=condition=Available cdi/cdi -n cdi --timeout=900s
  kubectl patch cdi cdi -n cdi --type=merge -p '{"spec":{"config":{"scratchSpaceStorageClass":"px-cdi-scratch"}}}'
  kubectl get cdi cdi -n cdi
  kubectl get pods -n cdi -o wide
  kubectl get cdiconfig config -o yaml
}

create_headlamp_basic_auth_secret() {
  local force_rotate="${1:-false}"
  local auth_dir="${LAB_BASE}/headlamp-auth"
  local auth_file="${auth_dir}/.htpasswd"
  local tron_home="" password="" password_confirm=""

  install -d -o root -g root -m 0700 "$auth_dir"

  # During upgrade, import the bcrypt hash previously created by the operator.
  if [[ "$force_rotate" != "true" && ! -s "$auth_file" ]]; then
    tron_home="$(getent passwd tron | cut -d: -f6 || true)"
    if [[ -n "$tron_home" && -s "${tron_home}/.headlamp-auth/.htpasswd" ]] && \
       grep -q '^vmadmin:\$2[aby]\$' "${tron_home}/.headlamp-auth/.htpasswd"; then
      install -o root -g root -m 0600 "${tron_home}/.headlamp-auth/.htpasswd" "$auth_file"
      log "Imported the existing vmadmin bcrypt hash from ${tron_home}/.headlamp-auth/.htpasswd. Plaintext password was not read or displayed."
    fi
  fi

  if [[ "$force_rotate" == "true" ]] || ! grep -q '^vmadmin:\$2[aby]\$' "$auth_file" 2>/dev/null; then
    if ! command -v htpasswd >/dev/null 2>&1; then
      log "Install apache2-utils to generate a bcrypt password hash"
      apt-get update
      DEBIAN_FRONTEND=noninteractive apt-get install -y apache2-utils
    fi
    [[ -r /dev/tty ]] || die "Headlamp Basic Auth password creation requires an interactive terminal."

    printf 'Create the password for Headlamp Basic Auth user vmadmin. Use at least 12 characters.\n' >/dev/tty
    IFS= read -r -s -p 'New password: ' password </dev/tty || die "Could not read the password from the terminal."
    printf '\n' >/dev/tty
    IFS= read -r -s -p 'Confirm password: ' password_confirm </dev/tty || die "Could not read the password confirmation."
    printf '\n' >/dev/tty
    [[ -n "$password" ]] || die "The password cannot be empty."
    [[ ${#password} -ge 12 ]] || die "Use a password with at least 12 characters."
    [[ "$password" == "$password_confirm" ]] || die "The password confirmation does not match."

    printf '%s\n' "$password" | htpasswd -B -C 12 -i -c "$auth_file" vmadmin >/dev/null 2>&1 || die "htpasswd failed to create the bcrypt entry."
    unset password password_confirm
    chown root:root "$auth_file"
    chmod 0600 "$auth_file"
    log "Created a bcrypt credential for Headlamp Basic Auth user vmadmin."
  else
    chown root:root "$auth_file"
    chmod 0600 "$auth_file"
    log "Reusing the existing local bcrypt credential for Headlamp user vmadmin."
  fi

  kubectl create secret generic headlamp-basic-auth \
    --namespace headlamp \
    --from-file=.htpasswd="$auth_file" \
    --dry-run=client -o yaml | kubectl apply -f -
  log "Kubernetes Secret headlamp-basic-auth is up to date."
}

write_headlamp_basic_proxy_manifest() {
  local dir="$1"
  cat > "${dir}/headlamp-basic-proxy.yaml" <<'PROXY'
apiVersion: v1
kind: ConfigMap
metadata:
  name: headlamp-basic-proxy-config
  namespace: headlamp
data:
  nginx.conf: |
    worker_processes 1;
    pid /tmp/nginx.pid;

    events {
      worker_connections 1024;
    }

    http {
      include /etc/nginx/mime.types;
      default_type application/octet-stream;

      map $http_upgrade $connection_upgrade {
        default upgrade;
        '' close;
      }

      access_log /dev/stdout;
      error_log /dev/stderr warn;

      client_body_temp_path /tmp/client_temp;
      proxy_temp_path /tmp/proxy_temp;
      fastcgi_temp_path /tmp/fastcgi_temp;
      uwsgi_temp_path /tmp/uwsgi_temp;
      scgi_temp_path /tmp/scgi_temp;

      server {
        listen 8080;
        server_name _;

        auth_basic "Klever Headlamp";
        auth_basic_user_file /etc/nginx/auth/.htpasswd;

        location / {
          proxy_pass http://headlamp.headlamp.svc.cluster.local:80;
          proxy_http_version 1.1;

          proxy_set_header Host $host;
          proxy_set_header X-Real-IP $remote_addr;
          proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
          proxy_set_header X-Forwarded-Proto $scheme;
          proxy_set_header Authorization "";
          proxy_set_header Upgrade $http_upgrade;
          proxy_set_header Connection $connection_upgrade;

          proxy_buffering off;
          proxy_read_timeout 3600s;
        }
      }
    }
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: headlamp-basic-proxy
  namespace: headlamp
spec:
  replicas: 1
  selector:
    matchLabels:
      app: headlamp-basic-proxy
  template:
    metadata:
      labels:
        app: headlamp-basic-proxy
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 101
        runAsGroup: 101
        fsGroup: 101
        fsGroupChangePolicy: OnRootMismatch
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: nginx
          image: nginx:alpine
          command: ["nginx", "-g", "daemon off;"]
          ports:
            - name: http
              containerPort: 8080
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop:
                - ALL
          resources:
            requests:
              cpu: 25m
              memory: 32Mi
            limits:
              cpu: 250m
              memory: 128Mi
          readinessProbe:
            tcpSocket:
              port: 8080
            initialDelaySeconds: 3
            periodSeconds: 5
          livenessProbe:
            tcpSocket:
              port: 8080
            initialDelaySeconds: 10
            periodSeconds: 10
          volumeMounts:
            - name: nginx-config
              mountPath: /etc/nginx/nginx.conf
              subPath: nginx.conf
              readOnly: true
            - name: auth
              mountPath: /etc/nginx/auth
              readOnly: true
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: nginx-config
          configMap:
            name: headlamp-basic-proxy-config
        - name: auth
          secret:
            secretName: headlamp-basic-auth
            defaultMode: 0440
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: headlamp-basic-proxy
  namespace: headlamp
spec:
  type: NodePort
  selector:
    app: headlamp-basic-proxy
  ports:
    - name: http
      port: 80
      targetPort: 8080
      nodePort: 30080
      protocol: TCP
PROXY
  chmod 0644 "${dir}/headlamp-basic-proxy.yaml"
}

install_headlamp() {
  require_root
  require_kubectl_admin
  command -v python3 >/dev/null || die "python3 required"
  local dir="${LAB_BASE}/headlamp-0.46.0"
  mkdir -p "$dir"
  if ! command -v helm >/dev/null 2>&1 || ! helm version --short | grep -q 'v3.22.2'; then
    local tarball="${dir}/helm-v3.22.2-linux-amd64.tar.gz"
    curl -fL https://get.helm.sh/helm-v3.22.2-linux-amd64.tar.gz -o "$tarball"
    echo 'ceb5ab7ba9f8e973a79c23fe68b5932dbf4f943cb2de0679aaf54e68794a9ffd  '"$tarball" | sha256sum -c -
    tar -xzf "$tarball" -C "$dir"
    install -m 0755 "${dir}/linux-amd64/helm" /usr/local/bin/helm
  fi
  helm version --short
  helm repo add headlamp https://kubernetes-sigs.github.io/headlamp/ 2>/dev/null || true
  helm repo update
  mkdir -p "${dir}/charts"
  helm pull headlamp/headlamp --version 0.46.0 --untar --untardir "${dir}/charts"
  local chart="${dir}/charts/headlamp"
  [[ -f "${chart}/Chart.yaml" ]] || die "Headlamp chart 0.46.0 did not unpack as expected."

  kubectl create namespace headlamp --dry-run=client -o yaml | kubectl apply -f -
  create_headlamp_basic_auth_secret false

  cat > "${dir}/headlamp-values.yaml" <<'VALUES'
replicaCount: 1
service:
  type: ClusterIP
  port: 80
serviceAccount:
  create: true
clusterRoleBinding:
  create: true
  clusterRoleName: cluster-admin
config:
  inCluster: true
  unsafeUseServiceAccountToken: true
  watchPlugins: true
pluginsManager:
  enabled: true
  configContent: |
    plugins:
      - name: headlamp_kubevirt
        source: https://artifacthub.io/packages/headlamp/headlamp-kubevirt/headlamp_kubevirt
        version: 0.3.1
    installOptions:
      parallel: true
      maxConcurrent: 2
VALUES
  helm lint "$chart" -f "${dir}/headlamp-values.yaml"
  helm template headlamp "$chart" --namespace headlamp -f "${dir}/headlamp-values.yaml" > "${dir}/headlamp-rendered.yaml"
  helm upgrade --install headlamp "$chart" --namespace headlamp -f "${dir}/headlamp-values.yaml" --wait --timeout 10m
  kubectl rollout status deployment/headlamp -n headlamp --timeout=600s

  write_headlamp_basic_proxy_manifest "$dir"
  kubectl apply --dry-run=server -f "${dir}/headlamp-basic-proxy.yaml"
  kubectl apply -f "${dir}/headlamp-basic-proxy.yaml"
  kubectl rollout status deployment/headlamp-basic-proxy -n headlamp --timeout=300s

  # Restrict NodePort listeners to the management subnet, matching the runbook.
  kubectl get configmap kube-proxy -n kube-system -o json > "${dir}/kube-proxy-configmap-before-nodeport-restriction.json"
  local patch
  patch="$(python3 - <<'PY'
import json, subprocess, yaml
raw=subprocess.check_output(['kubectl','get','configmap','kube-proxy','-n','kube-system','-o','json'], text=True)
cm=json.loads(raw)
key='config.conf'
cfg=yaml.safe_load(cm['data'][key])
cfg['nodePortAddresses']=['10.0.0.0/24']
print(json.dumps({'data':{key:yaml.safe_dump(cfg, sort_keys=False)}}))
PY
)"
  kubectl patch configmap kube-proxy -n kube-system --type=merge -p "$patch"
  kubectl rollout restart daemonset/kube-proxy -n kube-system
  kubectl rollout status daemonset/kube-proxy -n kube-system --timeout=300s
  kubectl get deployments,services -n headlamp -o wide
  echo "Headlamp URL: http://10.0.0.11:30080 (vmadmin Basic Auth; management LAN only; HTTP, no TLS)."
  echo "Rotate the Basic Auth password later with: sudo $0 headlamp-password"
  warn "Basic Auth users receive the Headlamp pod ServiceAccount permissions (cluster-admin). Do not expose this HTTP endpoint outside a trusted management network."
}

rotate_headlamp_password() {
  require_root
  require_kubectl_admin
  kubectl get deployment/headlamp-basic-proxy -n headlamp >/dev/null 2>&1 || die "Headlamp Basic Auth proxy is not installed. Run '$0 headlamp' first."
  create_headlamp_basic_auth_secret true
  kubectl rollout restart deployment/headlamp-basic-proxy -n headlamp
  kubectl rollout status deployment/headlamp-basic-proxy -n headlamp --timeout=300s
  log "Headlamp Basic Auth password rotated. Login name remains vmadmin."
}

cluster_status() {
  require_root
  require_kubectl_admin
  kubectl get nodes -o wide
  kubectl get pods -A -o wide
  kubectl get storageclass || true
  kubectl get storagecluster -A || true
  kubectl get kubevirt kubevirt -n kubevirt || true
  kubectl get cdi cdi -n cdi || true
  kubectl get deployments,services -n headlamp -o wide || true
}

main() {
  require_root
  local command="${1:-help}"
  shift || true
  case "$command" in
    prepare) prepare_node ;;
    inventory) disk_inventory ;;
    init) init_cluster ;;
    calico) install_calico ;;
    portworx-plan) plan_portworx ;;
    portworx) install_portworx "$@" ;;
    kubevirt) install_kubevirt ;;
    cdi) install_cdi ;;
    headlamp) install_headlamp ;;
    headlamp-password) rotate_headlamp_password ;;
    status) cluster_status ;;
    help|-h|--help) usage ;;
    *) usage; die "Unknown command: $command" ;;
  esac
}
main "$@"
