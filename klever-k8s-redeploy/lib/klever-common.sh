#!/usr/bin/env bash
# Shared, conservative helpers for Klever Kubernetes Lab redeployment.
# This library never formats, wipes, partitions, or initializes storage devices.

set -Eeuo pipefail

K8S_VERSION="1.37.4"
K8S_APT_VERSION="1.37.4-1.1"
CONTAINERD_VERSION="2.3.6-1~ubuntu.24.04~noble"
CRICTL_VERSION="v1.37.0"
POD_CIDR="172.20.0.0/16"
SERVICE_CIDR="10.96.0.0/12"
CRI_SOCKET="unix:///run/containerd/containerd.sock"
LAB_BASE="/opt/klever-lab"

log()  { printf '\n[%s] %s\n' "$(date '+%F %T')" "$*"; }
die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
warn() { printf '\nWARNING: %s\n' "$*" >&2; }

require_root() {
  [[ ${EUID} -eq 0 ]] || die "Запустіть через sudo: sudo $0 $*"
  [[ -n "${NODE_NAME:-}" && -n "${NODE_MGMT_IP:-}" && -n "${NODE_CLUSTER_IP:-}" && -n "${NODE_STORAGE_IP:-}" ]] || die "Node variables not initialized in node wrapper."
}

require_ubuntu_noble() {
  [[ -r /etc/os-release ]] || die "/etc/os-release not found."
  # shellcheck disable=SC1091
  source /etc/os-release
  [[ "${ID:-}" == "ubuntu" && "${VERSION_CODENAME:-}" == "noble" ]] || die "Потрібна Ubuntu 24.04 LTS (noble). Виявлено: ${PRETTY_NAME:-unknown}."
  [[ "$(dpkg --print-architecture)" == "amd64" ]] || die "Цей набір скриптів зафіксовано для amd64."
}

set_hostname_and_hosts() {
  log "Hostname та /etc/hosts для ${NODE_NAME}"
  hostnamectl set-hostname "$NODE_NAME"
  python3 - <<'PY'
from pathlib import Path
p = Path('/etc/hosts')
start = '# BEGIN KLEVER K8S LAB MANAGED BLOCK'
end = '# END KLEVER K8S LAB MANAGED BLOCK'
old = p.read_text().splitlines()
new = []
skip = False
for line in old:
    if line.strip() == start:
        skip = True
        continue
    if line.strip() == end:
        skip = False
        continue
    if not skip:
        new.append(line)
block = [
    start,
    '10.0.0.11 k8s-01.klever.dom k8s-01',
    '10.0.0.12 k8s-02.klever.dom k8s-02',
    '10.0.0.13 k8s-03.klever.dom k8s-03',
    '10.1.0.11 k8s-01-cluster',
    '10.1.0.12 k8s-02-cluster',
    '10.1.0.13 k8s-03-cluster',
    '10.2.0.11 k8s-01-storage',
    '10.2.0.12 k8s-02-storage',
    '10.2.0.13 k8s-03-storage',
    end,
]
p.write_text('\n'.join(new).rstrip() + '\n\n' + '\n'.join(block) + '\n')
PY
  chmod 644 /etc/hosts
}

check_network() {
  log "Перевірка статичних мережевих адрес та маршрутів"
  local missing=0
  local specs=("bond-lan:${NODE_MGMT_IP}" "bond-cluster:${NODE_CLUSTER_IP}" "bond-storage:${NODE_STORAGE_IP}")
  for spec in "${specs[@]}"; do
    local dev="${spec%%:*}" ip="${spec#*:}"
    if ! ip link show dev "$dev" >/dev/null 2>&1; then
      warn "Інтерфейс ${dev} відсутній. Перевірте VMware adapter → VMnet та Netplan."
      missing=1
      continue
    fi
    if ! ip -o -4 addr show dev "$dev" | awk -v expected="${ip}/24" '{for (i=1;i<=NF;i++) if ($i==expected) found=1} END{exit !found}'; then
      warn "На ${dev} не знайдено очікувану адресу ${ip}/24. Фактичні адреси: $(ip -o -4 addr show dev "$dev" | awk '{print $4}' | paste -sd, -)"
      missing=1
    fi
  done
  if ! ip route show default | grep -Eq '^default via 10\.0\.0\.1 dev bond-lan([[:space:]]|$)'; then
    warn "Default route не проходить через 10.0.0.1 dev bond-lan."
    missing=1
  fi
  if ! getent hosts download.docker.com >/dev/null 2>&1; then
    warn "DNS resolve для download.docker.com не працює. Перевірте DNS/gateway 10.0.0.1."
    missing=1
  fi
  if (( missing )); then
    ip -br link || true
    ip -br addr || true
    ip route || true
    die "Мережа не відповідає топології runbook. Скрипт не змінював Netplan. Спочатку вручну звірте фізичні NIC у VMware та налаштуйте bond-lan/bond-cluster/bond-storage."
  fi
  ping -c 2 -W 2 10.0.0.1 >/dev/null || warn "Gateway 10.0.0.1 не відповів на ICMP; продовжуємо, оскільки ICMP може бути заблокований."
  ip -br addr
  ip route
}

disable_swap() {
  log "Вимкнення swap"
  swapoff -a
  cp -a /etc/fstab "/etc/fstab.klever-backup-$(date +%Y%m%d-%H%M%S)"
  python3 - <<'PY'
from pathlib import Path
p = Path('/etc/fstab')
out = []
for line in p.read_text().splitlines():
    stripped = line.strip()
    if stripped and not stripped.startswith('#'):
        fields = stripped.split()
        if len(fields) >= 3 and fields[2] == 'swap':
            out.append('# disabled for Kubernetes by Klever redeploy script: ' + line)
            continue
    out.append(line)
p.write_text('\n'.join(out) + '\n')
PY
  [[ -z "$(swapon --show --noheadings 2>/dev/null)" ]] || die "Swap remains enabled."
}

configure_kernel() {
  log "Kernel modules та sysctl"
  cat > /etc/modules-load.d/kubernetes.conf <<'EOF_MODULES'
overlay
br_netfilter
EOF_MODULES
  modprobe overlay
  modprobe br_netfilter
  cat > /etc/sysctl.d/99-kubernetes-cri.conf <<'EOF_SYSCTL'
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF_SYSCTL
  sysctl --system >/dev/null
  sysctl net.bridge.bridge-nf-call-iptables net.bridge.bridge-nf-call-ip6tables net.ipv4.ip_forward
}

install_containerd() {
  log "Встановлення containerd ${CONTAINERD_VERSION}"
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor --yes -o /etc/apt/keyrings/docker.gpg
  chmod a+r /etc/apt/keyrings/docker.gpg
  local codename arch
  codename="$(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")"
  arch="$(dpkg --print-architecture)"
  printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu %s stable\n' "$arch" "$codename" > /etc/apt/sources.list.d/docker.list
  apt-get update
  if ! apt-cache madison containerd.io | awk '{print $3}' | grep -Fxq "$CONTAINERD_VERSION"; then
    apt-cache madison containerd.io || true
    die "containerd.io=${CONTAINERD_VERSION} недоступний у Docker APT repository. Не встановлюємо іншу версію автоматично."
  fi
  DEBIAN_FRONTEND=noninteractive apt-get install -y "containerd.io=${CONTAINERD_VERSION}"

  mkdir -p /etc/containerd
  if [[ ! -s /etc/containerd/config.toml ]]; then
    containerd config default > /etc/containerd/config.toml
  else
    cp -a /etc/containerd/config.toml "/etc/containerd/config.toml.klever-backup-$(date +%Y%m%d-%H%M%S)"
  fi

  # containerd.io may ship a config with disabled_plugins = ["cri"].
  # Kubernetes requires the CRI gRPC service, so remove only the "cri" entry
  # while preserving any unrelated disabled plugins.
  python3 - <<'PY'
from pathlib import Path
import json, re, tomllib
p = Path('/etc/containerd/config.toml')
text = p.read_text()
config = tomllib.loads(text)
disabled = config.get('disabled_plugins', [])
if not isinstance(disabled, list) or not all(isinstance(x, str) for x in disabled):
    raise SystemExit('ERROR: disabled_plugins is not a TOML string array; refusing to edit containerd config.')
if 'cri' in disabled:
    pattern = re.compile(r'(?ms)^disabled_plugins\s*=\s*\[.*?\][ \t]*(?:#[^\n]*)?(?=\n|$)')
    match = pattern.search(text)
    if not match:
        raise SystemExit('ERROR: found disabled_plugins.cri but could not safely locate its TOML assignment.')
    remaining = [name for name in disabled if name != 'cri']
    replacement = 'disabled_plugins = ' + json.dumps(remaining)
    text = text[:match.start()] + replacement + text[match.end():]
    config = tomllib.loads(text)
    if 'cri' in config.get('disabled_plugins', []):
        raise SystemExit('ERROR: CRI is still listed in disabled_plugins after edit.')
p.write_text(text)
PY

  python3 - <<'PY'
from pathlib import Path
p = Path('/etc/containerd/config.toml')
lines = p.read_text().splitlines()

def set_table_key(section: str, key: str, value: str) -> None:
    header = f'[{section}]'
    try:
        idx = next(i for i, line in enumerate(lines) if line.strip() == header)
    except StopIteration:
        if lines and lines[-1].strip():
            lines.append('')
        lines.extend([header, f'  {key} = {value}'])
        return
    end = len(lines)
    for i in range(idx + 1, len(lines)):
        if lines[i].lstrip().startswith('['):
            end = i
            break
    for i in range(idx + 1, end):
        stripped = lines[i].strip()
        if stripped.startswith(key) and '=' in stripped:
            lines[i] = f'  {key} = {value}'
            return
    lines.insert(idx + 1, f'  {key} = {value}')

set_table_key("plugins.'io.containerd.cri.v1.runtime'", 'device_ownership_from_security_context', 'true')
set_table_key("plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.runc.options", 'SystemdCgroup', 'true')
p.write_text('\n'.join(lines) + '\n')
PY

  grep -n -A4 -B1 "device_ownership_from_security_context\|SystemdCgroup" /etc/containerd/config.toml
  systemctl enable containerd >/dev/null
  systemctl restart containerd
  systemctl is-active --quiet containerd || die "containerd did not start."
  python3 - <<'PY'
import tomllib
from pathlib import Path
cfg = tomllib.loads(Path('/etc/containerd/config.toml').read_text())
if 'cri' in cfg.get('disabled_plugins', []):
    raise SystemExit('ERROR: CRI remains in disabled_plugins; refusing to continue.')
PY
  containerd --version
}

install_crictl() {
  log "Встановлення crictl ${CRICTL_VERSION}"
  local arch tarball
  arch="$(dpkg --print-architecture)"
  [[ "$arch" == "amd64" ]] || die "crictl binary у цьому скрипті зафіксовано для amd64."
  tarball="crictl-${CRICTL_VERSION}-linux-amd64.tar.gz"
  local work
  work="$(mktemp -d)"
  curl -fL "https://github.com/kubernetes-sigs/cri-tools/releases/download/${CRICTL_VERSION}/${tarball}" -o "${work}/${tarball}"
  tar -C /usr/local/bin -xzf "${work}/${tarball}" crictl
  rm -rf "$work"
  cat > /etc/crictl.yaml <<EOF_CRICTL
runtime-endpoint: ${CRI_SOCKET}
image-endpoint: ${CRI_SOCKET}
timeout: 10
debug: false
EOF_CRICTL
  crictl --version
  if ! crictl info >/dev/null 2>&1; then
    echo "===== containerd plugins =====" >&2
    ctr plugins ls | grep -Ei 'cri|TYPE' >&2 || true
    echo "===== recent containerd journal =====" >&2
    journalctl -u containerd -b --no-pager -n 80 >&2 || true
    die "CRI gRPC RuntimeService is unavailable. Check /etc/containerd/config.toml (especially disabled_plugins) before continuing."
  fi
  log "CRI RuntimeService is responding on ${CRI_SOCKET}."
}

install_kubernetes_packages() {
  log "Kubernetes APT repository та kubelet/kubeadm/kubectl ${K8S_VERSION}"
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.37/deb/Release.key | gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
  chmod 644 /etc/apt/keyrings/kubernetes-apt-keyring.gpg
  cat > /etc/apt/sources.list.d/kubernetes.list <<'EOF_K8S_REPO'
deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.37/deb/ /
EOF_K8S_REPO
  apt-get update
  for package in kubelet kubeadm kubectl; do
    if ! apt-cache madison "$package" | awk '{print $3}' | grep -Fxq "$K8S_APT_VERSION"; then
      apt-cache madison "$package" || true
      die "${package}=${K8S_APT_VERSION} недоступний. Не встановлюємо іншу версію автоматично."
    fi
  done
  DEBIAN_FRONTEND=noninteractive apt-get install -y \
    "kubelet=${K8S_APT_VERSION}" \
    "kubeadm=${K8S_APT_VERSION}" \
    "kubectl=${K8S_APT_VERSION}"
  apt-mark hold kubelet kubeadm kubectl containerd.io >/dev/null
  mkdir -p /etc/systemd/system/kubelet.service.d
  cat > /etc/systemd/system/kubelet.service.d/20-klever-node-ip.conf <<EOF_KUBELET
[Service]
Environment="KUBELET_EXTRA_ARGS=--node-ip=${NODE_MGMT_IP}"
EOF_KUBELET
  systemctl daemon-reload
  systemctl enable kubelet >/dev/null
  systemctl stop kubelet 2>/dev/null || true
  kubelet --version
  kubeadm version -o short
  kubectl version --client
}

install_common_packages() {
  log "Залежності ОС та Portworx"
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y \
    ca-certificates curl gpg gnupg jq openssl python3 python3-yaml \
    dmsetup mdadm lvm2 thin-provisioning-tools augeas-tools nvme-cli \
    socat conntrack ipset ebtables chrony
  systemctl enable --now chrony >/dev/null 2>&1 || true
  timedatectl status | sed -n '1,12p' || true
}

prepare_node() {
  require_root
  require_ubuntu_noble
  log "Підготовка ${NODE_NAME} (${NODE_MGMT_IP}, ${NODE_CLUSTER_IP}, ${NODE_STORAGE_IP})"
  set_hostname_and_hosts
  check_network
  disable_swap
  configure_kernel
  install_common_packages
  install_containerd
  install_crictl
  install_kubernetes_packages
  mkdir -p "$LAB_BASE"
  chmod 755 "$LAB_BASE"
  date -Is > "${LAB_BASE}/${NODE_NAME}.prepared"
  systemctl is-active containerd
  [[ "$(systemctl is-active kubelet || true)" != "active" ]] || warn "kubelet is active before kubeadm init/join; це допустимий проміжний стан, але його журнали можуть містити retry."
  log "PREPARE завершено для ${NODE_NAME}. Наступний крок — disk-inventory та рольова команда init/join."
}

disk_inventory() {
  require_root
  require_ubuntu_noble
  local outfile="/root/klever-disk-inventory-${NODE_NAME}-$(date +%Y%m%d-%H%M%S).txt"
  {
    echo "KLEVER DISK INVENTORY — ${NODE_NAME} — $(date -Is)"
    echo
    echo '===== ROOT SOURCE ====='
    findmnt -no SOURCE,TARGET,FSTYPE /
    echo
    echo '===== NVME LIST ====='
    nvme list || true
    echo
    echo '===== BLOCK DEVICES ====='
    lsblk -e7 -o NAME,PATH,TYPE,SIZE,TRAN,MODEL,SERIAL,WWN,FSTYPE,MOUNTPOINTS
    echo
    echo '===== BY-ID ====='
    ls -la /dev/disk/by-id 2>/dev/null || true
    echo
    echo '===== BY-PATH ====='
    ls -la /dev/disk/by-path 2>/dev/null || true
    echo
    echo '===== WIPEFS READ-ONLY SIGNATURE SCAN (-n) ====='
    while read -r dev; do
      [[ -n "$dev" ]] || continue
      echo "--- ${dev} ---"
      wipefs -n "$dev" || true
    done < <(lsblk -dpno PATH,TYPE | awk '$2=="disk" {print $1}')
    echo
    echo '===== KVM CHECK ====='
    grep -m1 -E 'vmx|svm' /proc/cpuinfo || true
    ls -l /dev/kvm /dev/vhost-net 2>/dev/null || true
  } | tee "$outfile"
  chmod 600 "$outfile"
  log "Inventory saved: ${outfile}"
  warn "Жоден диск не змінювався. Не використовуйте старі /dev/nvme0nX mapping без звірки SERIAL/WWN."
}

require_kubectl_admin() {
  export KUBECONFIG=/etc/kubernetes/admin.conf
  [[ -s "$KUBECONFIG" ]] || die "Не знайдено ${KUBECONFIG}. Спочатку виконайте kubeadm init."
  kubectl get --raw=/readyz >/dev/null 2>&1 || die "Kubernetes API не Ready."
}

wait_for_nodes_registered() {
  local expected=${1:-3}
  local count=0
  for _ in $(seq 1 60); do
    count="$(kubectl get nodes --no-headers 2>/dev/null | wc -l | tr -d ' ')"
    [[ "$count" -ge "$expected" ]] && return 0
    sleep 5
  done
  kubectl get nodes -o wide || true
  die "Очікувалося щонайменше ${expected} зареєстрованих вузлів, зараз ${count}."
}
