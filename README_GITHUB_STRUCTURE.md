# Repository structure

```text
.
├── README.md
├── README_UK.md
├── GITHUB_SYNC_UK.md
├── README_GITHUB_STRUCTURE.md
├── .gitignore
├── .gitattributes
├── docs/
│   ├── RELEASE_NOTES_v1.7.md
│   ├── images/
│   │   └── headlamp-vm-net-01.png
│   └── runbook/
│       ├── Klever_Kubernetes_KubeVirt_Portworx_Headlamp_Runbook_UK_v1.10.docx
│       └── Klever_Kubernetes_KubeVirt_Portworx_Headlamp_Runbook_UK_v1.10.pdf
└── klever-k8s-redeploy/
    ├── 01-k8s-01-control-plane.sh
    ├── 02-k8s-02-worker.sh
    ├── 03-k8s-03-worker.sh
    ├── 04-kube-ovn-networking.sh
    ├── SHA256SUMS
    ├── README_UK.md
    ├── lib/
    ├── templates/
    ├── artifacts/
    └── docs/images/
```

The `klever-k8s-redeploy/` directory retains the relative layout expected by the scripts. Run the scripts from that directory; do not move individual scripts away from `lib/` and `templates/`.
