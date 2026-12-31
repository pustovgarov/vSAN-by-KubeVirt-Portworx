# Klever Lab — release notes v1.7

**Release checkpoint:** 30 December 2026.

## Confirmed in the lab

- Kubernetes 1.37.4, three nodes Ready.
- Calico 3.33.1 remains the primary CNI with Pod CIDR `172.20.0.0/16`.
- Multus Thick Plugin v4.3.1 is installed on all three nodes; the NAD CRD is Established.
- Kube-OVN v1.16.15 is installed as a secondary CNI (`nonPrimaryCNI: true`).
- OVS 3.5.5 runs from Kube-OVN's `ovs-ovn` DaemonSet on all three nodes.
- `br-int` exists on all three nodes; Geneve uses `bond-cluster` at `10.1.0.11`, `.12`, and `.13`.
- OVN Central has three replicas, one per node.
- Private VM network `vm-net-01` exists: VPC `vpc-vm-net-01`, Subnet `10.20.10.0/24`, gateway `10.20.10.1`, `private: true`, `natOutgoing: false`, NAD `default/vm-net-01`.
- Two temporary Pods on `k8s-01` and `k8s-03` received Kube-OVN `net1` addresses and exchanged ICMP traffic in both directions without packet loss. They were subsequently scheduled for cleanup; verify absence before repeating the test.
- Headlamp's KubeVirt creation form lists `vm-net-01` as a Network Attachment with Bridge binding.

## Not yet implemented / not yet confirmed

- A KubeVirt VM using `vm-net-01` has not yet been created and boot-tested.
- Cleanup of `vm-net-test-01` and `vm-net-test-02` must be verified with `kubectl get pods -n default`.
- Additional VM subnets, VLAN trunk, external OVS uplink, OpenWrt routing, NAT, and VM Internet access are not implemented.
- The current `vm-net-01` is private and intentionally has no external uplink.

## Important architecture decisions

- Calico remains primary; Multus provides multi-network attachment; Kube-OVN is secondary.
- `bond-cluster` is Geneve transport. `bond-lan` is management. `bond-storage` is Portworx storage.
- OVS is managed by Kube-OVN. Do not independently attach the existing bond interfaces to OVS bridges.
- No fourth virtual NIC is planned at this stage.
