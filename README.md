# Klever Lab — Open Virtualization Platform with KubeVirt + Portworx

A staged, console-driven toolkit for deploying a lab-scale, open-source virtualization platform built on Kubernetes, **KubeVirt**, and **Portworx Enterprise**. The project aims to bring together the two core capabilities expected from a modern virtualization platform: **compute**, for running and managing virtual machines, and **resilient distributed storage**, for keeping VM disks persistent and protected across cluster nodes.

The target operating model is conceptually comparable to the combination of **VMware vSphere and vSAN**: KubeVirt provides the VM compute and lifecycle-management layer, while Portworx provides distributed, replicated storage for VM disks. This is an architectural and operational comparison, not a claim of feature-for-feature compatibility with VMware.

The current sandbox is implemented as three clean Ubuntu Server virtual machines hosted on **VMware Workstation**. Workstation is only the underlying environment used to run the lab nodes; it is not part of the target platform being built or evaluated. **The intended platform is not tied to VMware Workstation or to nested virtualization: the same Kubernetes + KubeVirt + Portworx architecture can, in principle, be deployed directly on compatible bare-metal servers.** A bare-metal deployment would require validating the server hardware, Linux drivers, network interfaces, storage devices, and adapting the host-preparation and disk-discovery steps to the actual hardware. The scripts in this repository currently target the documented three-node lab topology and should not be assumed to be a plug-and-play bare-metal installer. The platform's browser-based graphical management interface (GUI) is built on **Headlamp**, extended with the **KubeVirt plugin** for VM-oriented management.

> **Toolkit release:** v1.7 (2026-12-30).
>
> **Project scope:** This repository is designed for the documented Klever lab topology. It is not a generic Kubernetes installer and has not been presented as a production deployment framework. Review the configuration and the detailed runbook before using it in a different environment.

## Documentation

- [Ukrainian README](README_UK.md)
- [Installation and Operations Runbook (DOCX)](docs/runbook/Klever_Kubernetes_KubeVirt_Portworx_Headlamp_Runbook_UK_v1.10.docx)
- [Installation and Operations Runbook (PDF)](docs/runbook/Klever_Kubernetes_KubeVirt_Portworx_Headlamp_Runbook_UK_v1.10.pdf)
- [Release notes v1.7](docs/RELEASE_NOTES_v1.7.md)
- [Repository structure](README_GITHUB_STRUCTURE.md)
- [GitHub sync guide (Ukrainian)](GITHUB_SYNC_UK.md)

## Overview

The goal of this lab is to give the team a practical sandbox for building and operating a virtualized platform using an open-source, Kubernetes-based stack. The sandbox currently runs on VMware Workstation for convenience and repeatability, but the platform architecture is intended to be portable to compatible physical servers; VMware is a hosting choice for this lab, not a required component of the solution. Kubernetes acts as the infrastructure control plane, and **KubeVirt** adds virtual machines as first-class Kubernetes workloads. This means that VMs can be created, started, stopped, inspected, and managed using Kubernetes resources and tooling rather than relying on a conventional hypervisor management stack alone. For day-to-day visual operations, **Headlamp is the platform GUI**. Its **KubeVirt plugin** adds VM-oriented views and workflows alongside Headlamp’s standard Kubernetes resource management, giving administrators a single browser-based interface for working with the cluster and its virtual machines.

**Portworx Enterprise** provides the persistent storage layer. Instead of keeping VM disks tied to an individual hypervisor host, the lab uses distributed storage across the three nodes, with volume replication and storage services managed by Portworx. This gives virtual machines persistent disks backed by a resilient storage platform and lets the team explore how compute virtualization and shared storage work together.

The networking layer is designed separately from compute and storage. **Calico** remains the primary Kubernetes CNI; **Multus** provides additional network attachments, while **Kube-OVN** supplies isolated logical networks for workloads and future VM interfaces using **OVN** and **Open vSwitch (OVS)**. Geneve overlay traffic uses `bond-cluster` as its transport network.

At a conceptual level, the result is similar to the combination of **VMware vSphere and vSAN**: one layer runs and manages virtual machines, while another supplies shared, resilient storage for their disks. It is important to be precise, however: this project is **not** a feature-for-feature replacement for VMware, nor does it reproduce the same architecture or management experience. It is a hands-on way to evaluate an alternative built from Kubernetes, KubeVirt, and Portworx, and to understand the operational model behind it.

The sandbox is intended to help the team learn and validate practical workflows: deploying and managing VMs through both Kubernetes tooling and the Headlamp GUI, connecting them to Kubernetes networking, attaching persistent storage, observing storage and workload health, and exploring maintenance and recovery procedures in a controlled three-node environment. The main value is not simply running Kubernetes or containers; it is demonstrating how Kubernetes can also serve as the management platform for a virtualized infrastructure.

The toolkit automates the repeatable parts of preparing the operating system and deploying the platform, while retaining explicit checkpoints between major stages. Portworx disk discovery is performed live on all three nodes and is followed by two separate confirmations before the StorageCluster is applied.

The scripts are intentionally **not** a single unattended bootstrap. Network configuration, storage layout, and destructive provisioning decisions must be reviewed before proceeding.

## Lab architecture

| Role | Hostname | Management network | Kubernetes network | Storage network |
|---|---|---:|---:|---:|
| Control plane | `k8s-01` | `10.0.0.11/24` | `10.1.0.11/24` | `10.2.0.11/24` |
| Worker 1 | `k8s-02` | `10.0.0.12/24` | `10.1.0.12/24` | `10.2.0.12/24` |
| Worker 2 | `k8s-03` | `10.0.0.13/24` | `10.1.0.13/24` | `10.2.0.13/24` |

### Network design

- `bond-lan` — management network (`10.0.0.0/24`)
- `bond-cluster` — Kubernetes node-to-node network (`10.1.0.0/24`)
- `bond-storage` — Portworx storage network (`10.2.0.0/24`)
- Default gateway and DNS: `10.0.0.1`, through `bond-lan`
- Pod CIDR: `172.20.0.0/16`
- Service CIDR: `10.96.0.0/12`
- Kubernetes DNS domain: `cluster.local`

The VMware adapters are attached to separate VMnet networks. The scripts validate the expected Linux bond interfaces and addresses, but **do not create or modify Netplan configuration**. Map VMware virtual adapters to Linux NICs by MAC address and configure Netplan manually on each VM.

### VM networks — checkpoint 30 December 2026

Multus Thick `v4.3.1` and Kube-OVN `v1.16.15` are installed as the secondary-network layer. Calico remains the primary CNI for Pod CIDR `172.20.0.0/16`. Kube-OVN manages OVS inside its node Pods; OVS `3.5.5` and the `br-int` integration bridge are present on all three nodes. Geneve uses `bond-cluster` (`10.1.0.11–13`) for inter-node transport, while the three-replica OVN Central control plane communicates over management addresses `10.0.0.11–13`.

The first VM network is `vpc-vm-net-01` with Subnet `vm-net-01` (`10.20.10.0/24`, gateway `10.20.10.1`, `private: true`, `natOutgoing: false`) and NetworkAttachmentDefinition `default/vm-net-01`. Addresses `10.20.10.1–10.20.10.10` are excluded from dynamic allocation. Two temporary test Pods on `k8s-01` and `k8s-03` received secondary `net1` addresses `10.20.10.13` and `10.20.10.12`; ICMP connectivity succeeded in both directions (5/5 packets, no loss). Cleanup of these Pods has not been confirmed at this checkpoint. Before repeating the test or moving to the next stage, check `kubectl get pods -n default | grep vm-net-test`; if they remain, run `./04-kube-ovn-networking.sh cleanup-test-pods` from `klever-k8s-redeploy/`. Keep the VPC, Subnet, and NAD.

The Headlamp KubeVirt plugin lists `vm-net-01` in the VM creation form as a Network Attachment with Bridge binding. This confirms that the NAD is visible in the GUI; it does **not** confirm that a VM using this network has been created or boot-tested. Additional VM subnets, VLAN trunking, an external OVS uplink, OpenWrt routing/NAT, and guest Internet access are not implemented yet.

### Virtual machine and disk layout

The documented lab baseline uses Ubuntu Server 24.04.5 LTS (amd64), with nested virtualization enabled. Each VM has three NVMe virtual disks:

1. A system disk containing Ubuntu.
2. A dedicated Portworx data disk.
3. A dedicated Portworx metadata disk for PX-StoreV2 / internal KVDB.

The current VMware lab uses 128 GiB NVMe VMDKs. The disk scanner expects the documented three-NVMe layout and the lab-specific namespace convention described below. Do not assume that the same device order will be valid on other hypervisors or hardware.

## Software components

The package targets the following versions:

| Component | Version |
|---|---:|
| Ubuntu Server | 24.04.5 LTS |
| containerd | 2.3.6 |
| crictl | 1.37.0 |
| Kubernetes | 1.37.4 |
| Calico | 3.33.1 |
| Portworx Enterprise | 3.7.2 |
| Portworx Operator | 26.5.1 |
| KubeVirt | 1.10.0 |
| CDI | 1.67.0 |
| Helm | 3.22.2 |
| Headlamp | 0.46.0 |
| Headlamp KubeVirt plugin | 0.3.1 |
| Multus CNI (Thick) | 4.3.1 |
| Kube-OVN | 1.16.15 (Helm Chart v2) |
| Open vSwitch (inside Kube-OVN Pod) | 3.5.5 |

Versions are pinned in the scripts and manifests shipped with this package. Review them before adapting the toolkit to another Kubernetes release.

## Repository contents

```text
klever-k8s-redeploy/
├── 01-k8s-01-control-plane.sh
├── 02-k8s-02-worker.sh
├── 03-k8s-03-worker.sh
├── 04-kube-ovn-networking.sh
├── README_UK.md
├── SHA256SUMS
├── artifacts/
│   └── .gitkeep
├── docs/
│   └── images/
│       └── headlamp-vm-net-01.png
├── lib/
│   ├── klever-common.sh
│   ├── scan_portworx_node.py
│   └── generate_portworx_spec.py
└── templates/
    ├── kube-ovn-values.yaml
    ├── portworx-disk-scan-pod.yaml
    ├── portworx-spec-central-template.yaml
    ├── portworx-operator-26.5.1.yaml
    ├── vm-net-01.yaml
    └── vm-net-test-pods.yaml
```

Keep the directory structure intact. The scripts source the shared library and use the manifests and helper programs from the relative `lib/` and `templates/` directories.

## What the scripts do

### Node preparation

The `prepare` command performs the common operating-system and Kubernetes node preparation:

- Sets the node hostname and maintains the lab's `/etc/hosts` entries.
- Checks the three bond interfaces, configured addresses, default route, and DNS.
- Disables swap and updates the relevant `/etc/fstab` entries, preserving a backup.
- Loads the required kernel modules and applies Kubernetes sysctl settings.
- Installs the pinned containerd, crictl, kubelet, kubeadm, and kubectl versions.
- Configures the containerd CRI and systemd cgroup settings.
- Installs Portworx prerequisite packages.

It does not run `apt full-upgrade`, reboot the VM, or automatically generate Netplan configuration.

### Kubernetes and platform deployment

The control-plane script runs the cluster stages explicitly: Kubernetes initialization, Calico installation, Portworx planning and installation, KubeVirt, CDI, and Headlamp. The worker scripts prepare the two worker nodes and join them to the cluster.

The networking extension is separate in `04-kube-ovn-networking.sh`: `preflight`, `multus`, `kube-ovn`, `vm-net-01`, `verify`, `test-pods`, and `cleanup-test-pods`. It does not modify Netplan or existing bond interfaces and is not launched as part of the initial bootstrap.

### Portworx disk discovery and provisioning safeguards

Portworx disk selection is specific to the documented VMware lab:

- The scanner identifies the root filesystem disk using the host's mount information and the block-device ancestry.
- The root disk is excluded from Portworx.
- The lab layout expects NVMe namespace ID `1` for the system disk, `2` for the data disk, and `3` for the metadata disk.
- Stable EUI-based `/dev/disk/by-id/` paths are used in the generated StorageCluster specification. Volatile names such as `/dev/nvme0n1` are not used as persistent disk identifiers.
- Candidate data and metadata devices are checked for partitions, filesystems, mount points, signatures, and device-mapper / RAID holders. Ambiguous or unexpected layouts stop the process.
- The scanner uses temporary privileged Kubernetes Pods for read-only host-device inspection. Host mounts are read-only; the scanner does not run `wipefs -a`, `mkfs`, `pvcreate`, or other block-device write operations.

Run `portworx-plan` first and inspect the generated files. The `portworx` command repeats discovery immediately before provisioning, compares the results, performs a server-side dry run, and requires two separate interactive confirmations before applying the StorageCluster.

**Important:** Applying the StorageCluster is the provisioning step. Portworx may initialize the explicitly selected devices. Use only the intended, verified, disposable lab disks. Never point this configuration at a system disk or a disk containing data that must be retained. Do not change the namespace-ID assignment unless the scanner and generated specification are deliberately redesigned and validated for the new environment.

### Headlamp access

Headlamp is deployed as an internal `ClusterIP` service behind an Nginx Basic Authentication reverse proxy. The proxy is exposed on NodePort `30080` and restricted to the management subnet `10.0.0.0/24`.

Default access endpoint for this lab:

```text
http://10.0.0.11:30080
```

The installer provisions the `vmadmin` account interactively and stores a bcrypt password hash in a Kubernetes Secret. To rotate the password, run:

```bash
sudo ./01-k8s-01-control-plane.sh headlamp-password
```

**Security warning:** This lab configuration uses a shared Headlamp ServiceAccount with cluster-wide administrative permissions. Anyone who knows the Basic Auth credentials can therefore administer the cluster. Basic Auth is served over HTTP in this configuration; it does not encrypt credentials in transit. Keep the endpoint on a trusted, isolated management network. Do not expose it directly to the Internet or an untrusted network. Add HTTPS and an appropriate identity/access model before considering remote access.

## Requirements and preparation

Before running the scripts:

1. Create three clean Ubuntu Server 24.04.5 LTS (amd64) VMs.
2. Enable nested virtualization in the VMware VM settings.
3. Configure three virtual network adapters per VM and map them to the management, cluster, and storage VMnet networks.
4. Configure `bond-lan`, `bond-cluster`, and `bond-storage` with the addresses in the architecture table. Set the default route through `10.0.0.1` on `bond-lan`.
5. Create one system NVMe VMDK and two additional 128 GiB NVMe VMDKs per VM, following the documented device order.
6. Create the administrative account `tron` on all nodes.
7. Update Ubuntu and reboot before starting the deployment scripts.
8. Copy the complete `klever-k8s-redeploy` directory, including `lib/` and `templates/`, to the same path on all three nodes.

Verify the network before deploying Kubernetes:

```bash
ip -br link
ip -br addr
ip route
```

Check connectivity between all nodes on all three networks. Do not continue if any required interface, address, route, or inter-node path is missing.

## Deployment workflow

Run one stage at a time. Do not skip ahead if a stage has not completed successfully.

### 1. Prepare and inventory all nodes

On `k8s-01`:

```bash
cd ~/klever-k8s-redeploy
sudo ./01-k8s-01-control-plane.sh prepare
sudo ./01-k8s-01-control-plane.sh inventory
```

On `k8s-02`:

```bash
cd ~/klever-k8s-redeploy
sudo ./02-k8s-02-worker.sh prepare
sudo ./02-k8s-02-worker.sh inventory
```

On `k8s-03`:

```bash
cd ~/klever-k8s-redeploy
sudo ./03-k8s-03-worker.sh prepare
sudo ./03-k8s-03-worker.sh inventory
```

Review the network checks and NVMe inventory on every node. The inventory command is read-only.

### 2. Initialize the control plane

On `k8s-01`:

```bash
sudo ./01-k8s-01-control-plane.sh init
```

The script initializes Kubernetes and prints the worker join token and CA hash. The token is valid for 24 hours by default. Treat it as a secret.

### 3. Join the worker nodes

On `k8s-02`:

```bash
sudo ./02-k8s-02-worker.sh join
```

On `k8s-03`:

```bash
sudo ./03-k8s-03-worker.sh join
```

Then, on `k8s-01`, check that all three nodes are registered:

```bash
kubectl get nodes -o wide
```

### 4. Install Calico

After both workers have joined, on `k8s-01`:

```bash
sudo ./01-k8s-01-control-plane.sh calico
```

The configured Calico networking uses VXLAN, disables BGP, and detects node addresses on `bond-cluster`. Wait until all three nodes report `Ready` before proceeding.

### 5. Plan and install Portworx

First run the read-only discovery and plan:

```bash
sudo ./01-k8s-01-control-plane.sh portworx-plan
```

Review the generated output:

```bash
sudo less /opt/klever-lab/portworx/portworx-disks.auto-discovered.json
sudo less /opt/klever-lab/portworx/portworx-spec.generated.yaml
```

Only after confirming that the correct data and metadata devices have been selected on all three nodes, run:

```bash
sudo ./01-k8s-01-control-plane.sh portworx
```

Read each confirmation prompt carefully. Do not confirm if the detected EUI identifiers, device roles, or generated specification are unexpected. Wait for the StorageCluster to reach `Running` and verify the Portworx nodes and pools before moving on.

### 6. Install KubeVirt, CDI, and Headlamp

On `k8s-01`, after Portworx and its required StorageClasses are ready:

```bash
sudo ./01-k8s-01-control-plane.sh kubevirt
sudo ./01-k8s-01-control-plane.sh cdi
sudo ./01-k8s-01-control-plane.sh headlamp
```

The Headlamp stage prompts for the `vmadmin` password if no existing bcrypt hash is available. The script does not display the plaintext password.

## Verification

The control-plane script provides a read-only summary:

```bash
sudo ./01-k8s-01-control-plane.sh status
```

Useful additional checks include:

```bash
kubectl get nodes -o wide
kubectl get pods -A -o wide
kubectl get tigerastatus
kubectl get storagecluster -n portworx
kubectl get storagenodes -n portworx
kubectl get storageclass
kubectl get kubevirt kubevirt -n kubevirt
kubectl get cdi cdi -n cdi
kubectl get deployments,services -n headlamp -o wide
kubectl get daemonsets,deployments -n kube-system | grep -E 'kube-multus|kube-ovn|ovn-central|ovs-ovn'
kubectl get vpcs
kubectl get subnets
kubectl get network-attachment-definitions -n default
```

For Portworx health, execute `pxctl status` inside a running `px-cluster` Pod and verify that all expected storage nodes and pools are online. For the built-in KVDB, check `pxctl service kvdb members` and verify that all three members report `HEALTHY=true` during normal operation.

## Planned lab shutdown and restart

The following procedure is for a **full shutdown of this three-node lab**, not for rolling maintenance of one node while the cluster remains in service. Stop or shut down all guest workloads first and make sure no application is performing storage I/O. Check that no KubeVirt VMs or VMIs are running:

```bash
kubectl get vm,vmi -A
```

Before shutdown, verify that the nodes are healthy, Portworx reports operational status, and all three internal KVDB members are healthy. Then mark all Kubernetes nodes unschedulable:

```bash
kubectl cordon k8s-01 k8s-02 k8s-03
```

For a complete lab shutdown, do not attempt to force-evict Portworx storage or KVDB Pods. The Portworx PodDisruptionBudgets (`px-storage` and `px-kvdb`) intentionally protect the minimum number of available members; a `drain` may be blocked by these budgets. Do not delete the PDBs, force-delete Portworx Pods, or use `px/service=stop` as a substitute for host shutdown.

Power off the VMs in this order, keeping the control plane until last:

1. `k8s-02`
2. `k8s-03`
3. `k8s-01`

Run this command inside each VM:

```bash
sudo systemctl poweroff
```

### Restart

1. Start `k8s-01` first and wait until the Kubernetes API is available.
2. Start `k8s-02` and `k8s-03`.
3. Wait until all three Kubernetes nodes are `Ready` and the Portworx Pods and StorageNodes have recovered.
4. Verify `pxctl status` reports Portworx operational and `pxctl service kvdb members` reports all three KVDB members as healthy.
5. Only then allow scheduling again:

```bash
kubectl uncordon k8s-01 k8s-02 k8s-03
```

Do not use this full-cluster shutdown procedure for individual-node maintenance. A single-node maintenance operation requires a separate Portworx-aware plan.

## Verify the VM networking stage

```bash
kubectl get nodes -o wide
kubectl get pods -n kube-system -o wide | grep -E 'kube-multus|kube-ovn|ovn-central|ovs-ovn'
kubectl get vpcs
kubectl get subnets
kubectl get network-attachment-definitions -n default
kubectl get subnet vm-net-01 -o jsonpath='Private: {.spec.private} Ready: {.status.conditions[?(@.type=="Ready")].status}\n'
```

Expected `vm-net-01`: `10.20.10.0/24`, gateway `10.20.10.1`, `private=true`, `natOutgoing=false`, `Ready=True`. Each node's OVS `br-int` should have Geneve ports to the other two nodes, and `ovn-encap-ip` should match its `bond-cluster` IP.

**Smoke-test cleanup:** the two temporary Pods have not yet been confirmed deleted. Check before the next stage; keep the VPC, Subnet, and NAD.

## Operational and safety notes

- Keep the original Portworx Central bundle and generated manifests for reference. Review generated StorageCluster YAML before applying it.
- Never use `/dev/nvme0nX` names from an earlier deployment as a permanent disk map. VMware can enumerate NVMe devices differently between VMs or boots.
- The namespace-ID-to-device-role mapping is specific to the documented VMware lab. Revalidate it after changing VM hardware or disk attachment order.
- Do not use `useAll: true`, `forceUseDisks: true`, or a broad disk selector for this lab configuration.
- Do not run `kubeadm reset`, delete the StorageCluster, or wipe/repartition disks as a troubleshooting shortcut. These actions can destroy cluster or storage data.
- A Portworx PVC StorageClass may use `reclaimPolicy: Delete`; deleting a PVC can delete the associated Portworx volume. Check the StorageClass and volume lifecycle before deleting claims.
- The Prometheus deployment in this lab may use `emptyDir` for its time-series data. Recreating that Pod or deleting its `emptyDir` removes the local metrics history. Use persistent storage if retaining monitoring history is required.
- Preserve the local Headlamp bcrypt file and Kubernetes Secret if you want to keep the current `vmadmin` credentials. Use the `headlamp-password` command for password rotation.
- Core scripts `01`–`03` do not configure Netplan or create guest VMs. Multus/Kube-OVN are available as a separate optional networking stage through `04-kube-ovn-networking.sh`; it is not run automatically.

## Script command reference

| Node | Command | Purpose |
|---|---|---|
| `k8s-01` | `prepare` | Prepare the control-plane VM |
| `k8s-01` | `inventory` | Read-only NVMe inventory |
| `k8s-01` | `init` | Initialize Kubernetes control plane |
| `k8s-01` | `calico` | Install Calico |
| `k8s-01` | `portworx-plan` | Discover disks and generate a Portworx plan |
| `k8s-01` | `portworx` | Install the Portworx Operator and apply the confirmed StorageCluster |
| `k8s-01` | `kubevirt` | Install KubeVirt |
| `k8s-01` | `cdi` | Install CDI |
| `k8s-01` | `headlamp` | Install Headlamp behind Basic Auth |
| `k8s-01` | `headlamp-password` | Rotate the Headlamp Basic Auth password |
| `k8s-01` | `status` | Print a read-only cluster summary |
| `k8s-02` | `prepare`, `inventory`, `join` | Prepare, inspect, and join worker 1 |
| `k8s-03` | `prepare`, `inventory`, `join` | Prepare, inspect, and join worker 2 |

## Networking extension commands

Run on `k8s-01` as user `tron`, one stage at a time:

```bash
./04-kube-ovn-networking.sh preflight
./04-kube-ovn-networking.sh multus
./04-kube-ovn-networking.sh kube-ovn
./04-kube-ovn-networking.sh vm-net-01
./04-kube-ovn-networking.sh verify
./04-kube-ovn-networking.sh test-pods   # optional smoke test
./04-kube-ovn-networking.sh cleanup-test-pods
```

`test-pods` creates two temporary smoke-test Pods with the secondary `net1` interface. `cleanup-test-pods` deletes only those Pods and leaves the VPC, Subnet, and NAD in place. As of the 30 Dec 2026 checkpoint, deletion of the temporary Pods has not yet been confirmed.

## Integrity check

The package includes `SHA256SUMS`. From the package directory, verify the files with:

```bash
cd klever-k8s-redeploy
sha256sum -c SHA256SUMS
```

## License and responsibility

No license has been specified in this repository yet. Unless a license file is added, all rights remain with the respective copyright holders and reuse or redistribution may be restricted.

This toolkit is provided for laboratory and educational use. You are responsible for validating the hardware, network, storage devices, versions, access controls, and recovery procedures in your environment before running it.
