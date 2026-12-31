# Klever Lab — Release Notes v1.7

## Platform

- Kubernetes `1.37.4` on three Ubuntu Server nodes.
- Calico `3.33.1` remains the primary CNI (Pod CIDR `172.20.0.0/16`).
- Portworx Enterprise `3.7.2` with Operator `26.5.1` provides distributed storage.
- KubeVirt `1.10.0`, CDI `1.67.0`, Headlamp `0.46.0`, and the Headlamp KubeVirt plugin `0.3.1` provide VM lifecycle and browser-based management.

## Secondary networking

- Multus Thick `4.3.1` provides additional network attachments.
- Kube-OVN `1.16.15` runs as the secondary CNI; it deploys and manages OVS `3.5.5` through the `ovs-ovn` DaemonSet.
- Geneve overlay transport uses `bond-cluster` (`10.1.0.0/24`); OVN Central uses the management network.
- Private VM network: VPC `vpc-vm-net-01`, Subnet `vm-net-01` (`10.20.10.0/24`, gateway `10.20.10.1`), NAD `default/vm-net-01`, `private: true`, `natOutgoing: false`.

## Deployment sequence

1. Prepare and inventory all nodes.
2. Initialize the Kubernetes control plane and join workers.
3. Install Calico.
4. Inventory NVMe devices and prepare Portworx.
5. Deploy Portworx.
6. Install QEMU/KVM, KubeVirt, CDI, and Headlamp.
7. Deploy Multus, Kube-OVN, and OVS networking with `04-kube-ovn-networking.sh`: `preflight` → `multus` → `kube-ovn` → `vm-net-01` → `verify`.

Optional connectivity smoke testing uses `test-pods` followed by `cleanup-test-pods`.

## Repository documentation

The repository contains independent English and Ukrainian Word Runbooks. Each root README links only to its matching-language document. Runbook filenames and cover pages do not carry a separate edition number. Create PDF copies from Word when needed; PDF exports are not maintained as parallel repository files.
