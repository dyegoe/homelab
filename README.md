# Homelab

A three-node bare-metal Kubernetes cluster on [Talos Linux](https://www.talos.dev/), managed end to
end from this repository: the Talos machine configs, every cluster addon, and multi-environment
promotion for the applications it hosts. After the one-time bootstrap, a cluster change is a git
commit — Talos machine-config changes and upgrades are the main thing still pushed from a
workstation (`omnictl cluster template sync`, since the cluster joined
[Omni](#omni-cluster-management)), and those come from a template in this repo too.

I run it to learn, and to have somewhere real to break things. It hosts my personal website and a
couple of side projects, and this README doubles as the runbook I actually operate from, so it is
long and specific on purpose: incidents, gotchas, and the reasoning behind each decision are
written down next to the thing they apply to.

## Stack at a glance

| Layer         | What                                                                                             | Notes                                                                                                        |
| ------------- | ------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------ |
| OS            | Talos Linux (SecureBoot images, enforced on all but muhu: #265), 3 control planes + 2 workers    | Managed by [Omni](#omni-cluster-management) (SaaS, Hobby tier) from a cluster template, `talos/cluster.yaml` |
| Networking    | Cilium (kube-proxy replacement, native routing), Gateway API, BGP peering with a Mikrotik router | LoadBalancer IPs are advertised over BGP, not L2                                                             |
| GitOps        | ArgoCD (self-managed), App-of-Apps for addons, ApplicationSet + `charts/tenant` for hosted apps  | [Renovate](https://docs.renovatebot.com/) opens the version-bump PRs                                         |
| Delivery      | Kargo + Argo Rollouts                                                                            | Warehouse → `dev` (automatic) → `prd` (manual approval), provisioned per app from one `config.json`          |
| Secrets       | External Secrets Operator backed by 1Password; Sealed Secrets for the single bootstrap token     | Reloader restarts consumers on rotation                                                                      |
| Edge          | cert-manager (Let's Encrypt, Cloudflare DNS-01), external-dns, Cloudflare Tunnel                 | Internal services share one wildcard cert, terminated at the Gateway                                         |
| Storage       | Longhorn, CloudNativePG                                                                          |                                                                                                              |
| Observability | kube-prometheus-stack, Loki, Alloy (pod logs + Talos host logs), Alertmanager → Telegram         | Addons with a live Prometheus target ship their own Grafana dashboard as a `ConfigMap`                       |

Versions are pinned where ArgoCD and Omni read them (`argocd/addons/*.yaml`,
`argocd/install/kustomization.yaml`, `talos/cluster.yaml`), not repeated here — Renovate keeps those
moving, and a version table in a README only rots.

## Worth reading

If you are here to see how things are done rather than to operate the cluster, start with:

- [GitOps](#gitops) — why Helm values are always files and never `--set` flags: the incident that
  made it a rule, and how the same structure is what makes Renovate's PRs reviewable.
- [Bootstrap (from zero)](#bootstrap-from-zero) — the imperative day-0 minimum, and the handover
  after which nothing is applied by hand again.
- [Kargo](#kargo) and the [gotchas accumulated building the first app](#adding-a-new-standalone-app-via-kargo)
  — real multi-environment promotion, including the failures that only showed up live: a CI
  feedback loop, a health check that flipped Stages unhealthy, and an RBAC watch that could never
  succeed.
- [External Secrets Operator](#external-secrets-operator) — the migration off the 1Password
  Operator, and the silent-field gotcha that took ArgoCD's own repo access down mid-migration.
- [Observability](#observability) — the CRD split that avoids a sync-order deadlock, and which
  upstream dashboards were rebuilt rather than ported, and why.
- [Known log noise](#known-log-noise-resolved-in-kubernetes-v137) (closed) and the
  [ESO known issue](#known-issue-sdk-wasm-instance-wedges-after-a-network-error-recheck-when-onepassword-sdk-go-moves-past-v050)
  (open) — known issues written up with root cause and an explicit recheck trigger, each tracked by
  a GitHub issue (see [Tracking work](#tracking-work)).

## Repository layout

```text
talos/            # Omni cluster template (cluster.yaml), Talos config patches, upgrade healthchecks
argocd/           # ArgoCD bootstrap: its own install, the addon App-of-Apps, the tenant ApplicationSet
addons/<name>/    # one directory per addon: helm/values.yaml, extra manifests, Grafana dashboards
apps/<name>/      # one config.json per hosted application, consumed by charts/tenant
charts/tenant/    # Helm chart provisioning a tenant app: ArgoCD Applications + Kargo Project/Warehouse/Stages
nanopi-r1/        # config files of the NUT server (UPS), and deploy.sh to compare or install them
scripts/          # pre-commit helper (kustomize build + kubeconform validation)
renovate.json     # automated version bumps for charts, images, and the ArgoCD install tag
```

### Tracking work

Deferred changes, known issues and accepted gaps are tracked as
[GitHub issues](https://github.com/dyegoe/homelab/issues), not in files in this repo. Issues labelled
[`known-issue`](https://github.com/dyegoe/homelab/issues?q=is%3Aissue+is%3Aopen+label%3Aknown-issue) have a workaround in place and an
explicit **recheck trigger** (e.g. "the next Talos upgrade", "an ESO release bumps the 1Password SDK
past v0.5.0"). When the trigger fires, recheck and update or close the issue. Decided-against items
are closed as _not planned_, so the reasoning stays searchable. The longer write-ups in this README
(root cause, evidence, runbook) stay here and link to their tracking issue.

## Table of Contents

- [Homelab](#homelab)
  - [Stack at a glance](#stack-at-a-glance)
  - [Worth reading](#worth-reading)
  - [Repository layout](#repository-layout)
    - [Tracking work](#tracking-work)
  - [Table of Contents](#table-of-contents)
  - [Initial Cluster Setup](#initial-cluster-setup)
    - [Hardware Specifications](#hardware-specifications)
    - [Network configuration](#network-configuration)
    - [Talos Linux installation](#talos-linux-installation)
    - [Network CNI](#network-cni)
  - [Omni (cluster management)](#omni-cluster-management)
    - [Etcd backups](#etcd-backups)
  - [Full cluster shutdown](#full-cluster-shutdown)
  - [UPS and clean shutdown (NUT)](#ups-and-clean-shutdown-nut)
    - [NUT server (NanoPi R1)](#nut-server-nanopi-r1)
    - [NUT clients (the nodes)](#nut-clients-the-nodes)
    - [Tests and what's still open](#tests-and-whats-still-open)
  - [Cluster Upgrades](#cluster-upgrades)
    - [Upgrading Talos Linux](#upgrading-talos-linux)
      - [Known issue (resolved): kexec reboot hung a node during upgrades](#known-issue-resolved-kexec-reboot-hung-a-node-during-upgrades)
    - [Upgrading Kubernetes](#upgrading-kubernetes)
      - [Known issue (resolved): Omni's kubelet upgrade patch conflicted with machine.kubelet](#known-issue-resolved-omnis-kubelet-upgrade-patch-conflicted-with-machinekubelet)
  - [GitOps](#gitops)
    - [Architecture](#architecture)
    - [Bootstrap (from zero)](#bootstrap-from-zero)
    - [Adding a new Application (the pattern)](#adding-a-new-application-the-pattern)
    - [Adopting existing (non-GitOps) resources](#adopting-existing-non-gitops-resources)
    - [Standalone apps (ApplicationSet)](#standalone-apps-applicationset)
    - [Current Applications](#current-applications)
    - [Renovate](#renovate)
    - [Kargo](#kargo)
    - [Adding a new standalone app via Kargo](#adding-a-new-standalone-app-via-kargo)
    - [Rotating the ArgoCD repo credential](#rotating-the-argocd-repo-credential)
    - [Forcing an immediate refresh (GitHub webhook)](#forcing-an-immediate-refresh-github-webhook)
  - [Advanced Networking](#advanced-networking)
    - [Mikrotik BGP configuration](#mikrotik-bgp-configuration)
  - [External Secrets Operator](#external-secrets-operator)
    - [Installation](#installation)
    - [How to use](#how-to-use)
    - [Known gotcha: URLs, Notes, and Sections aren't extracted](#known-gotcha-urls-notes-and-sections-arent-extracted)
    - [Creating a docker-registry (imagePullSecret) item](#creating-a-docker-registry-imagepullsecret-item)
    - [Migrating a bootstrap secret to External Secrets Operator](#migrating-a-bootstrap-secret-to-external-secrets-operator)
    - [Known issue: SDK WASM instance wedges after a network error (recheck when onepassword-sdk-go moves past v0.5.0)](#known-issue-sdk-wasm-instance-wedges-after-a-network-error-recheck-when-onepassword-sdk-go-moves-past-v050)
  - [Observability](#observability)
    - [Architecture](#architecture-1)
    - [Accessing Grafana](#accessing-grafana)
    - [Viewing logs](#viewing-logs)
    - [Alerting (Telegram)](#alerting-telegram)
    - [Metrics dashboards](#metrics-dashboards)
    - [Known log noise (resolved in Kubernetes v1.37)](#known-log-noise-resolved-in-kubernetes-v137)
  - [Storage (Longhorn)](#storage-longhorn)
    - [Backups (Cloudflare R2)](#backups-cloudflare-r2)
    - [Volume health alerts](#volume-health-alerts)
    - [Known issue (mitigated): removed system snapshot never purged, volume uses ~2x its size](#known-issue-mitigated-removed-system-snapshot-never-purged-volume-uses-2x-its-size)
  - [Postgres backups (CloudNativePG → R2)](#postgres-backups-cloudnativepg--r2)
    - [How it's wired](#how-its-wired)
    - [Enabling backups on an existing Cluster: gotchas](#enabling-backups-on-an-existing-cluster-gotchas)
    - [Recovery runbook and drill](#recovery-runbook-and-drill)
  - [Remote herdr sessions](#remote-herdr-sessions)
    - [Connecting](#connecting)
    - [First-time setup](#first-time-setup)
    - [What survives a restart](#what-survives-a-restart)
    - [Maintenance](#maintenance)
  - [Bootstrap sequence summary](#bootstrap-sequence-summary)
  - [Development (pre-commit hooks)](#development-pre-commit-hooks)

## Initial Cluster Setup

> **Note**: This section documents the manual bootstrap process performed before GitOps is established.

### Hardware Specifications

Read from the running nodes on 2026-12-24 (`talosctl get` `systeminformation`, `processors`,
`memorymodules` and `disks`, and the SMBIOS tables for the memory type). All memory is DDR4 SO-DIMM,
two modules per node with both slots used. It runs slower than the modules' rating on every node.
vormsi was read the same way on 2026-12-27; its BIOS reports the modules' rating as 2133 MT/s, but both
part numbers are sold as DDR4-2400.

- `kihnu.nodes.ee`: HP EliteDesk 800 G3 DM 35W (since 2026-12-08). The original 800 G2 board stopped
  POSTing after Secure Boot key enrolment on 2026-12-06 (#265); this board took over its RAM and
  NVMe and joined as a new Omni machine.
  - BIOS: P21 02.49
  - CPU: i5-7500T 4 CPUs @ 2.70GHz
  - RAM: 32 GB (2x 16 GB) DDR4-3200 G.Skill F4-3200C22-16GRS, running at 2400 MT/s
  - NVMe SSD: 1 TB (`/dev/nvme0n1`) SAMSUNG MZVLB1T0HALR-000H2
- `muhu.nodes.ee`: HP EliteDesk 800 G2 DM 35W
  - BIOS: N21 02.63
  - CPU: i5-6500T 4 CPUs @ 2.50GHz
  - RAM: 32 GB (2x 16 GB) DDR4-3200 G.Skill F4-3200C22-16GRS, running at 2133 MT/s
  - NVMe SSD: 1 TB (`/dev/nvme0n1`) SAMSUNG MZVLB1T0HALR-000H2
- `ruhnu.nodes.ee`: Lenovo ThinkCentre M910q (10MUS0J600)
  - BIOS: M1AKT35A
  - CPU: i5-6500T 4 CPUs @ 2.50GHz
  - RAM: 32 GB (2x 16 GB) DDR4-3200 Lexar LD4AS016G-3200ST, running at 2133 MT/s
  - NVMe SSD: 1 TB (`/dev/nvme0n1`) KINGSTON SNV2S1000G
- `sorgu.nodes.ee`: HP EliteDesk 800 G2 DM 65W (worker, since 2026-12-24). It replaced the HP ProDesk
  400 G2 that was sorgu from 2026-12-02, and joined as a new Omni machine.
  - BIOS: N21 02.63
  - CPU: i5-6500 4 CPUs @ 3.20GHz
  - RAM: 16 GB (2x 8 GB) DDR4-2400 Samsung M471A1K43CB1-CRC, running at 2133 MT/s
  - NVMe SSD: 256 GB (`/dev/nvme0n1`) OSC PCIe 256GB: Talos install disk
  - SATA SSD: 256 GB SanDisk SD8TB8U-256G (WWID `naa.5001b448b4e79c4c`): Longhorn only, a `partition`
    user volume at `/var/mnt/longhorn` (per-machine patch in `talos/cluster.yaml`)
- `vormsi.nodes.ee`: HP ProDesk 400 G2 Mini (worker, since 2026-12-27; it was sorgu from 2026-12-02 to
  2026-12-24)
  - BIOS: N23 02.45
  - CPU: i5-6500T 4 CPUs @ 2.50GHz
  - RAM: 16 GB (2x 8 GB) DDR4-2400, one Hynix HMA81GS6AFR8N-UH and one Micron 8ATF1G64HZ-2G3B1,
    running at 2133 MT/s
  - NVMe SSD: 256 GB (`/dev/nvme0n1`) INTEL SSDPEKKF256G7L: Talos install disk
  - SATA SSD: 256 GB SAMSUNG MZ7LN256 (WWID `naa.5002538d41205f3c`): Longhorn only, like sorgu's

The control planes keep Longhorn in a directory on the install disk's EPHEMERAL partition. A node with
a second disk can give Longhorn the whole disk instead, by overriding the cluster-wide `longhorn`
`UserVolumeConfig` in its `Machine` document as sorgu does.

### Network configuration

- Network gateway: Mikrotik Chateau 5G ax (S53UG+M-5HaxD2HaxD), RouterOS 7.25.2, `172.31.85.1`
  (`ee.dyn.dyego.com.br`); also the CAPsMAN controller for the Wi-Fi
- Wi-Fi access point: Mikrotik hAP ax² (C52iG-5HaxD2HaxD), RouterOS 7.25.2, `172.31.85.2`
  (`ee2.dyn.dyego.com.br`); a CAPsMAN-managed CAP serving the same SSID
- Network switch: Mikrotik CSS326-24G-2S+, SwOS v2.19, `172.31.85.3` (`switch-ee`).
  Port 13 only links at 100 Mb/s: don't use it (#327)
- Monitoring: all three are polled over SNMP by the `snmp-exporter` addon (#248). The routers use
  SNMPv3 (user `snmp-exporter`, SHA256/AES, allow-listed to `172.31.86.0/24`); the switch uses
  SNMPv2c. Credentials are in the 1Password item `homelab-snmp-exporter`. Grafana dashboard:
  **MikroTik (SNMP)** (`addons/snmp-exporter/dashboards/mikrotik-snmp.json`)
- VLAN 86 CIDR: 172.31.86.0/24
  - Gateway: 172.31.86.1
- VIP for API server: 172.31.86.10 (k8s.nodes.ee)
- Static DHCP lease for nodes
  - 172.31.86.11 (kihnu.nodes.ee)
  - 172.31.86.12 (muhu.nodes.ee)
  - 172.31.86.13 (ruhnu.nodes.ee)
  - 172.31.86.14 (sorgu.nodes.ee)
  - 172.31.86.15 (vormsi.nodes.ee)
- NUT server (NanoPi R1): 172.31.86.20, see [UPS and clean shutdown (NUT)](#ups-and-clean-shutdown-nut)
- Cilium BGP peering with Mikrotik router — see [Advanced Networking](#advanced-networking)

### Talos Linux installation

> **Archived: the topf era.** The cluster was built with [`topf`](https://github.com/postfinance/topf)
> (`talos/topf.yaml`, per-role patch directories, a SOPS-encrypted secrets bundle) and imported into
> Omni on 2026-10-20. Those files were removed once the [Omni cluster template](#omni-cluster-management)
> took over. Commit [`473d3cf`](https://github.com/dyegoe/homelab/tree/473d3cf) is the last one with
> them: [`talos/`](https://github.com/dyegoe/homelab/tree/473d3cf/talos) and the runbook as it was
> ([installation](https://github.com/dyegoe/homelab/blob/473d3cf/README.md#talos-linux-installation),
> [upgrades](https://github.com/dyegoe/homelab/blob/473d3cf/README.md#cluster-upgrades)). Start there if
> the cluster ever has to leave Omni. `talos/secrets.yaml` in that commit still holds the etcd
> encryption (secretbox) key the cluster uses today, since the 2026-10-26 rotations replaced only the
> Talos and Kubernetes CAs, so keep the age private key that decrypts it
> (`$XDG_CONFIG_HOME/sops/age/keys.txt`) backed up.

To add or replace a node now (sorgu, 2026-12, is the worked example):

1. **Network**: give the node a static DHCP lease on VLAN 86 (`vlan86-homelab` on the Chateau,
   commented with the FQDN) and an untagged VLAN 86 port: on the CSS326, VLAN 86 as the port's
   default VLAN; on the Chateau's bridge (VLAN filtering on):

   ```text
   /interface bridge port set [find interface=etherN] pvid=86 frame-types=admit-only-untagged-and-priority-tagged
   ```

2. **Media**: in the Omni UI, **Download Installation Media**: the `talos.version` from
   `talos/cluster.yaml`, `amd64`, SecureBoot ISO, with the `systemExtensions` from the same file
   (`siderolabs/iscsi-tools` and `siderolabs/util-linux-tools` for Longhorn, `siderolabs/nut-client`
   for the [UPS](#ups-and-clean-shutdown-nut)). The image
   carries the Omni join token (treat it as a secret, delete it after). Write it to a USB stick (check
   the device with `lsblk -d -o NAME,SIZE,MODEL,TRAN` first):

   ```bash
   sudo dd if=<omni-image>.iso of=/dev/sdX bs=4M status=progress conv=fsync oflag=direct && sync
   ```

3. **Secure Boot enrollment** (bare metal doesn't enroll the keys automatically: Talos's default
   `secure-boot-enroll` mode only does it in VMs,
   [docs](https://docs.siderolabs.com/talos/v1.14/platform-specific-installations/bare-metal-platforms/secureboot#secureboot-with-sidero-labs-images)).
   Without this the firmware either refuses the ISO ("Selected boot image did not authenticate", HP
   factory keys) or boots it unverified (`secureboot: false`, as on the original three nodes: #265).
   On the HP BIOS (F10 → Advanced → Secure Boot Configuration): _Legacy Support Disable and Secure
   Boot Enable_, tick **Clear Secure Boot Keys**, save, and confirm the 4-digit code on the next boot.
   The firmware is now in setup mode. Boot the USB stick (F9), hold Esc for the systemd-boot menu,
   choose **`Enroll Secure Boot keys: auto`**; it enrolls and reboots. Boot the stick again. Set
   _After Power Loss_ to _Power On_ while in the BIOS. Afterwards the machine only boots
   Sidero-signed images.
   - **Enroll from a stick that also adds Microsoft's keys.** Omni's ISO enrolls Sidero's keys only,
     and the original kihnu (800 G2, BIOS 02.47) never POSTed again after that (#265). With
     Microsoft's keys added, the 800 G3 enrolled fine, and so did another 800 G2 (the current sorgu,
     updated to BIOS 02.63 first). Omni's media presets can't set it, so use a separate,
     enrollment-only Image Factory ISO with no join token (the Talos version on it doesn't matter),
     then boot the Omni ISO to join:

     ```bash
     # schematic: customization.secureboot.includeWellKnownCertificates: true
     curl -LO https://factory.talos.dev/image/fa8e05f142a851d3ee568eb0a8e5841eaf6b0ebc8df9a63df16ac5ed2c04f3e6/v1.14.7/metal-amd64-secureboot.iso
     ```

   - **A disk that held Talos must be wiped before the node first boots.** Booting it runs the old
     install, which rejoins the cluster with its old config, outside Omni (the reused kihnu disk
     came back as a Ready node with Longhorn scheduling on it). Boot the Omni ISO and pick
     `Talos (<version>) (Reset system disk)`, then boot the stick's plain entry: the disk no longer
     boots on its own until Omni installs Talos. If the machine first connected to Omni before the
     wipe, remove its stale entry in Omni's Machines page and boot again: otherwise it reconnects
     under a random ID instead of its SMBIOS UUID (observed, not documented).
   - **Wipe a second disk that Longhorn will use, before the node joins.** Any old partitions on it
     (sorgu's SanDisk came with Windows 11) leave no room for the `longhorn` partition: the volume goes
     to `failed` with `have not enough space`, and Longhorn silently uses `/var/mnt/longhorn` on the
     install disk instead. Omni's machine status lists the disks but not their partitions, so check
     before racking the machine. To fix it after joining, see
     [below](#second-disk-not-empty-when-the-node-joined).
4. The node appears under **Machines** in maintenance mode. Copy its ID (`…` → **Copy Machine ID**)
   and check `omnictl get machinestatus <id> -o yaml`: `securitystate.secureboot: true`, and the
   disks under `hardware.blockdevices`. The maintenance API isn't reachable on the LAN once the node
   is connected to Omni, so read the disks there, not with `talosctl --insecure`. Prefer a disk's
   `wwid` (or `serial`, when Talos reports one) over `/dev/sd*` in selectors.
5. In `talos/cluster.yaml`, add the ID to `Workers.machines` for a worker, or to
   `ControlPlane.machines` when replacing a control plane (keep an odd etcd member count: 3 → 4 adds
   no fault tolerance). Add a `Machine` document with `install.disk` (check it against
   `hardware.blockdevices`) and a hostname patch like the others. Control-plane-only config (the VIP,
   `cluster.etcd`, `KubeAPIServerConfig` and the other control-plane component documents) lives in
   `ControlPlane.patches`, because Talos rejects it on a worker. Open a PR,
   then `diff` and `sync` as described in [Omni](#omni-cluster-management). See Omni's
   [scale up or down](https://docs.siderolabs.com/omni/cluster-management/scale-your-cluster/scale-a-cluster-up-or-down)
   docs.

   **Remove the USB stick once Talos is installed**, at the first restart after the `sync`. If the
   machine boots the stick again, Talos finds itself installed on the disk and stops there on purpose
   (`talos.halt_if_installed=1` on the ISO,
   [`haltIfInstalled`](https://github.com/siderolabs/talos/blob/v1.14.7/internal/app/machined/pkg/runtime/v1alpha1/v1alpha1_sequencer_tasks.go#L1323-L1342)).
   It then answers ping, but has no Talos API and stays disconnected in Omni, as sorgu did on
   2026-12-24. Pull the stick and power-cycle it; no second `sync` is needed.

6. Add the node to [Hardware Specifications](#hardware-specifications) and the static leases above.

To replace a node under the same name, remove the old one first (its own PR and `sync`), then add the
new one:

1. `kubectl drain <node> --ignore-daemonsets --delete-emptydir-data`, and check that no Longhorn
   replica is left on it.
2. Turn off Longhorn scheduling on it before the `sync`. `kubectl drain` doesn't do that, and Longhorn
   then keeps the old node's record: its webhook refuses to delete a node that still allows scheduling
   ([`validator.go`](https://github.com/longhorn/longhorn-manager/blob/v1.13.1/webhook/resources/node/validator.go#L316-L325),
   seen when the ProDesk left on 2026-12-24). If the record is already stuck, the same patch lets
   Longhorn delete it by itself:

   ```bash
   kubectl -n longhorn-system patch nodes.longhorn.io <node> --type merge -p '{"spec":{"allowScheduling":false}}'
   ```

3. `sync` the removal with the old machine still powered on, so Omni can reset it. Power it off once
   it's back in maintenance mode.

History: the configs were first generated with [`talhelper`](https://github.com/budimanjojo/talhelper),
which was archived upstream on 2026-08-26 and vendored a pre-release Talos machinery that generated a
wrong `KubeEtcdEncryptionConfig` key name during the Talos v1.14.0 multi-doc migration (commit
`e186c23` moved to topf). topf was replaced by Omni on 2026-10-20 (import) and 2026-10-27 (cluster
template).

#### Second disk not empty when the node joined

Done on sorgu on 2026-12-24. Only do this while the node holds no Longhorn replicas:

1. Find the disk Longhorn created on the install disk, turn off its scheduling, then remove it (as two
   patches; Longhorn refuses to remove a disk that still allows scheduling):

   ```bash
   kubectl -n longhorn-system get nodes.longhorn.io <node> -o jsonpath='{.spec.disks}'
   kubectl -n longhorn-system patch nodes.longhorn.io <node> --type merge -p '{"spec":{"disks":{"<disk>":{"allowScheduling":false}}}}'
   kubectl -n longhorn-system patch nodes.longhorn.io <node> --type merge -p '{"spec":{"disks":{"<disk>":null}}}'
   ```

2. Check the model and WWID of the second disk, wipe it (this erases everything on it) and reboot:

   ```bash
   talosctl -n <ip> get disk sda -o yaml | grep -E 'model|wwid'
   talosctl -n <ip> wipe disk sda
   talosctl -n <ip> reboot
   ```

3. Check that `u-longhorn` is `ready` on the second disk, and only then add it back to Longhorn
   (`storageReserved` is 30% of the disk, in bytes):

   ```bash
   talosctl -n <ip> get volumestatus u-longhorn
   kubectl -n longhorn-system patch nodes.longhorn.io <node> --type merge -p '{"spec":{"disks":{"sata-ssd":{"path":"/var/mnt/longhorn","diskType":"filesystem","allowScheduling":true,"evictionRequested":false,"storageReserved":76780226150,"tags":[]}}}}'
   ```

### Network CNI

Talos comes up with no CNI here — `talos/patches/platform.yaml` removes the default Flannel and
`talos/patches/control-plane-components.yaml` disables kube-proxy, since Cilium replaces both — so nodes
stay `NotReady` until Cilium is installed. ArgoCD can't do that first install: its own pods need a
working pod network. Cilium is therefore the one addon that gets an imperative first install, which
ArgoCD then adopts once it is running (see
[Adopting existing (non-GitOps) resources](#adopting-existing-non-gitops-resources)).

Install it from the **same values file ArgoCD will use**, `addons/cilium/helm/values.yaml`, at the
chart version pinned in `argocd/addons/cilium.yaml` — never from a hand-typed list of `--set`
flags; the [GitOps](#gitops) section explains the incident behind that rule. The only overrides are
the four `ServiceMonitor` toggles: those CRDs don't exist until `prometheus-operator-crds` syncs,
so the chart would fail to apply them on a fresh cluster. ArgoCD switches them back on when it
adopts the release.

```bash
# Gateway API CRDs first - Cilium's Gateway API support needs them present at install time.
GATEWAY_API_TAG=$(grep -m1 targetRevision argocd/addons/gateway-crds.yaml | awk '{print $2}')
kubectl apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_TAG}/experimental-install.yaml

# Cilium, from the repo's values file at the pinned chart version.
CILIUM_VERSION=$(grep -m1 targetRevision argocd/addons/cilium.yaml | awk '{print $2}')
helm repo add cilium https://helm.cilium.io/ && helm repo update
helm install cilium cilium/cilium \
  --namespace kube-system \
  --version "${CILIUM_VERSION}" \
  -f addons/cilium/helm/values.yaml \
  --set prometheus.serviceMonitor.enabled=false \
  --set envoy.prometheus.serviceMonitor.enabled=false \
  --set operator.prometheus.serviceMonitor.enabled=false \
  --set hubble.metrics.serviceMonitor.enabled=false

cilium status --wait
```

BGP peering with the router, the LoadBalancer IP pool, and the Hubble UI route are plain manifests
under `addons/cilium/` and arrive with the `cilium` `Application` — see
[Advanced Networking](#advanced-networking).

## Omni (cluster management)

The cluster `k8s-nodes-ee` was imported into [Omni](https://omni.siderolabs.com/) SaaS (Hobby tier:
free, up to 10 nodes) with `omnictl cluster import` and unlocked on 2026-10-20. Omni now owns the
machine configs, Talos/Kubernetes upgrades and CA lifecycle; the local Talos API is no longer the way
in, so use `omnictl` / the Omni UI (not direct `talosctl apply-config`).

- **Cluster template**: `talos/cluster.yaml` is the source of truth for the cluster
  ([reference](https://docs.siderolabs.com/omni/reference/cluster-templates)): the Talos and
  Kubernetes versions, the system extensions, the machines, the config patches
  (`talos/patches/`: cluster-wide, plus control-plane-only and worker-only ones in the `ControlPlane`
  and `Workers` documents; per-machine hostnames inline), and the Longhorn upgrade healthcheck
  (`talos/healthchecks/`, with its RBAC in `talos/manifests/`). Change it in git, open a PR, then:

  ```bash
  # Fresh clone, or the template or password changed: render the gitignored NUT patch first
  op inject -f -i talos/patches/nut-client.tpl.yaml -o talos/patches/nut-client.rendered.yaml

  omnictl cluster template validate -f talos/cluster.yaml
  omnictl cluster template diff -f talos/cluster.yaml     # review: only what the PR changed
  omnictl cluster template sync -f talos/cluster.yaml
  omnictl cluster template status -f talos/cluster.yaml   # waits until the cluster is ready
  ```

  The template needs `talos/patches/nut-client.rendered.yaml`, which is not in git because it holds the
  NUT password (see [NUT clients](#nut-clients-the-nodes)). `diff` prints that password when the patch
  changes, so don't paste its output anywhere unchecked.

  Sync creates, updates and **deletes** the resources the template owns, so make changes in the
  template, not in the UI: a later sync overwrites UI edits. Before syncing after a while, `diff`
  shows any such drift (`omnictl cluster template export -c k8s-nodes-ee` prints the live state as
  a template). File paths in the template resolve against `talos/`, so the commands work from the
  repo root. Control planes can't be locked in Omni, so a patch change rolls across all nodes one
  at a time; watch `kubectl get nodes -w` and Cilium/etcd while it runs.

  The template was adopted on 2026-10-27 from `omnictl cluster template export`, with `idOverride`
  keeping the existing ConfigPatch IDs, so the first sync only changed comments and added the
  extensions list, the healthcheck and its RBAC. All nodes run the same schematic (check it with
  `talosctl get extensions`); adding or removing an extension changes the ID and
  triggers a rolling upgrade. Never publish the full ID: anyone who has it can download the schematic
  from Image Factory without logging in, and it embeds the Omni join token.

- **Access**: day to day through Omni: `omnictl kubeconfig -c k8s-nodes-ee` (context
  `nodes-k8s-nodes-ee`, OIDC via Omni's proxy) and `omnictl talosconfig -c k8s-nodes-ee`. Both need
  Omni and the internet. The pre-import admin kubeconfig/talosconfig died with the CA rotation
  (2026-10-26).
- **Break-glass (Omni or internet down)**: a `cluster-admin` ServiceAccount token kubeconfig that
  talks straight to the VIP (kept in the API server certificate via `certExtraSANs` in
  `talos/patches/control-plane-components.yaml`). Generating it needs a working context, so it has to exist
  **before** an outage: it is merged into the workstation's `~/.kube/config` as context
  `k8s-nodes-ee-break-glass` (usable fully offline), with a second copy in 1Password. Create/refresh
  it with `kubectl apply -k break-glass/` and `break-glass/kubeconfig.sh`; revoke it by deleting the
  `kube-system/break-glass-admin-token` Secret. It is not ArgoCD-managed on purpose. Regenerate it
  after a Kubernetes CA rotation, and test it now and then (`kubectl --context
k8s-nodes-ee-break-glass get nodes`). A ServiceAccount token was chosen over a client certificate
  because it never expires and can be revoked; Kubernetes can't revoke a client cert short of a CA
  rotation. There is no Talos-level equivalent on SaaS: a talosconfig that bypasses Omni
  (`omnictl talosconfig --break-glass`) needs Sidero support to enable it.
- **Rollback / import backup**: the pre-import machine configs are stored in 1Password (document),
  never in this repo — they contain secrets.
- **Not carried over from topf**: `SecurityProfileConfig` (Omni sets `workloadIsolation: true`
  itself) and `UnattendedInstallConfig` (install-time only; a new node's install disk is the
  `install.disk` of its `Machine` document).
- **CA rotation** (`omnictl cluster -n k8s-nodes-ee secret rotate talos-ca` / `kubernetes-ca`, done
  2026-10-26 to clear `tainted-by-importing`): no reboots. After the Kubernetes CA, approve the
  pending `kubelet-serving` CSRs (`kubectl certificate approve …`) and restart
  `kubelet-serving-cert-approver`, otherwise `logs`/`exec` fail; then find pods still logging
  `x509: certificate signed by unknown authority` and delete them (ArgoCD, Argo Rollouts, Reloader)
  or `rollout restart` CoreDNS. Most controllers (Cilium, Longhorn, Alloy, Prometheus, ESO, Kargo)
  recovered on their own.

### Etcd backups

Omni takes a daily etcd snapshot (`features.backupConfiguration.interval: 24h` in
`talos/cluster.yaml`) and uploads it to the Cloudflare R2 bucket `omni-etcd-backup`. On Omni SaaS
you bring your own S3-compatible storage: until an `EtcdBackupS3Configs` resource exists,
`omnictl get etcdbackupoverallstatus` reports `s3` / `not initialized`
([docs](https://docs.siderolabs.com/omni/cluster-management/etcd-backups)).

- **Encryption**: Omni encrypts every snapshot with a random per-cluster key it generates and keeps
  in its own state
  ([`etcd_backup_encryption.go`](https://github.com/siderolabs/omni/blob/main/internal/backend/runtime/omni/controllers/omni/etcd_backup_encryption.go),
  [`crypt.go`](https://github.com/siderolabs/omni/blob/main/internal/backend/runtime/omni/controllers/omni/internal/etcdbackup/crypt/crypt.go)).
  The bucket contents are useless without Omni, and only restore through Omni. They protect
  against losing the cluster's etcd, not against losing the Omni account.
- **Storage**: a separate bucket from `longhorn-backup`, with an R2 API token scoped to **Object
  Read & Write on that bucket only**. Omni never deletes old snapshots, so the bucket has a
  lifecycle rule that deletes objects after 30 days. Each snapshot is about the etcd DB size
  (~80 MB, `talosctl -n 172.31.86.11 etcd status`), so ~2.4 GB at steady state. That fits the R2
  free tier (10 GB-month) together with the Longhorn backups (see [Backups](#backups-cloudflare-r2)).
- **Credentials**: 1Password item `homelab-omni-etcd-backup` in the `Kubernetes` vault, with the
  other homelab items (fields `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_ENDPOINTS`).
  `talos/omni-resources/etcd-backup-s3-config.yaml` holds only `op://` references. The S3 config is
  account-wide in Omni, so it isn't part of the cluster template.

Set up (one time; mutating, run it yourself):

1. Cloudflare dashboard → R2: create bucket `omni-etcd-backup` (Standard storage class, not
   Infrequent Access). Under the bucket's **Settings → Object lifecycle rules**, add a rule that
   deletes objects 30 days after upload.
2. R2 → **Manage API tokens** → create a token with **Object Read & Write**, applied to bucket
   `omni-etcd-backup` only, with **no client IP filtering**: Omni SaaS calls R2 from Sidero's
   servers, so a token limited to the home IP fails Omni's validation with `ListObjects ... 403
AccessDenied` while the same keys work from the workstation.
3. Create the 1Password item with the token's keys and the account's S3 endpoint
   (`https://<account-id>.r2.cloudflarestorage.com`, the same endpoint as `homelab-longhorn-r2-backup`):

   ```bash
   op item create --vault Kubernetes --category "API Credential" --title homelab-omni-etcd-backup \
     'AWS_ACCESS_KEY_ID[text]=<access key id>' \
     'AWS_SECRET_ACCESS_KEY[password]=<secret access key>' \
     "AWS_ENDPOINTS[text]=$(op read 'op://Kubernetes/homelab-longhorn-r2-backup/AWS_ENDPOINTS')"
   ```

4. Give Omni the S3 config, check it, then enable the schedule:

   ```bash
   omnictl apply -f <(op inject -i talos/omni-resources/etcd-backup-s3-config.yaml)
   omnictl get etcdbackupoverallstatus          # CONFIGURATION ERROR empty
   omnictl cluster template diff -f talos/cluster.yaml
   omnictl cluster template sync -f talos/cluster.yaml
   ```

   With no previous backup, Omni takes the first one right away.

**Alerting**: Omni SaaS metrics don't reach this cluster's Prometheus, so the `omni-backup-check`
addon (`addons/omni-backup-check/`) runs a CronJob every 4h that lists the bucket with a read-only R2
token (1Password item `homelab-omni-etcd-backup-ro`, IP-filtered to the home IP the cluster egresses
from) and **fails** if the newest snapshot is older than 26h or the bucket can't be listed.
kube-prometheus-stack's built-in `KubeJobFailed` then fires to Telegram after 15m. The reason is in
the failed pod's log (`kubectl -n omni-backup-check logs job/<name>`). Failed Jobs expire after 5h,
so the alert resolves within 5h of the first good run.

Check by hand:

```bash
omnictl get etcdbackupoverallstatus      # LAST BACKUP STATUS / ERROR / TIME
omnictl get etcdbackup -l omni.sidero.dev/cluster=k8s-nodes-ee
```

A manual backup (e.g. before a risky change): apply an `EtcdManualBackups` resource with the
current time, as in the [docs](https://docs.siderolabs.com/omni/cluster-management/etcd-backups#create-a-manual-backup).
To restore, follow
[Restore etcd of a cluster managed by cluster templates](https://docs.siderolabs.com/omni/cluster-management/restore-etcd-of-a-cluster-managed-by-cluster-templates).
It recreates the cluster from the template with a `bootstrapSpec` that points at the snapshot.

## Full cluster shutdown

For powering off all five nodes at once (moving hardware, power work). Last used 2026-12-31, to move
the rack onto the UPS (before that on 2026-11-08, with the three control planes only). It's mutating,
so the user runs it.

**Why `--force`**: by default `talosctl shutdown` cordons and drains the node first. That works for
one node, not all of them. After the second control plane goes down, etcd has 1 of 3 members and no quorum, so
the API is gone and the last drain can't finish. The last node also has nowhere to evict to, and
Longhorn's instance-manager PodDisruptionBudgets block its drain anyway. `--force` skips the
cordon/drain. The kubelet still terminates pods ("Pod was terminated in response to imminent node
shutdown"), and Longhorn reattaches the volumes on boot. Expect them to go `faulted` for a moment first:
on 2026-12-31 all 7 did, for up to about a minute, and then recovered by themselves.

**Before**: start from a healthy cluster (every node Ready, every Longhorn volume `healthy`). A
local etcd snapshot is cheap insurance, since the Omni [backups](#etcd-backups) only restore
through Omni. Keep it out of this repo, as it contains the cluster's Secrets:

```bash
kubectl get nodes
kubectl -n longhorn-system get volumes.longhorn.io
talosctl -n 172.31.86.11 etcd snapshot ~/etcd-pre-shutdown-$(date +%F).db
```

**Shut down** all five together:

```bash
talosctl -n 172.31.86.11,172.31.86.12,172.31.86.13,172.31.86.14,172.31.86.15 shutdown --force
```

Wait until all five are off before unplugging. Omni shows the machines as disconnected, and
there are no Telegram alerts, since Alertmanager runs in the cluster.

**While moving**: the new switch ports must carry VLAN 86 (static IPs and the `172.31.86.10` VIP
depend on it), and each node keeps its own install disk (`/dev/nvme0n1`).

**Power on** all five at about the same time: etcd needs 2 of its 3 members (the control planes) before
the API answers. The workers, sorgu and vormsi, have no etcd member. Then check:

1. Nodes Ready, and etcd has all 3 members, none stuck as a learner:
   `talosctl -n 172.31.86.11 etcd members`
2. Longhorn volumes back to `healthy` (`degraded` while a replica rebuilds is fine).
3. Cilium BGP is `established` to the Mikrotik on every node, and the LoadBalancer services have
   their `172.31.100.x` IPs:

   ```bash
   for p in $(kubectl -n kube-system get pods -l k8s-app=cilium -o name); do
     kubectl -n kube-system exec "$p" -c cilium-agent -- cilium shell -- bgp/peers
   done
   kubectl get svc -A --field-selector spec.type=LoadBalancer
   ```

4. ArgoCD apps Synced/Healthy.
5. Every ExternalSecret `SecretSynced`. An outage is exactly what can wedge the 1Password SDK; if
   they stay NotReady, see
   [Known issue: SDK WASM instance wedges after a network error](#known-issue-sdk-wasm-instance-wedges-after-a-network-error-recheck-when-onepassword-sdk-go-moves-past-v050).

**Clean up afterwards**:

- The pods killed by the shutdown stay behind, each already replaced. Containers that exited
  non-zero leave `Failed`/`Error` pods; those that exited 0 on SIGTERM leave `Succeeded`/`Completed`
  ones (31 on 2026-11-08, e.g. argocd-server, cert-manager, website). Pod GC only collects
  terminated pods past `--terminated-pod-gc-threshold` (default 12500), so delete both. For
  `Succeeded`, only delete the ReplicaSet-owned pods: Job pods (e.g. `omni-backup-check` runs) are
  `Succeeded` too, and their history and logs are worth keeping.

  ```bash
  kubectl delete pods -A --field-selector=status.phase=Failed
  kubectl get pods -A --field-selector=status.phase=Succeeded \
    -o jsonpath='{range .items[?(@.metadata.ownerReferences[0].kind=="ReplicaSet")]}{.metadata.namespace} {.metadata.name}{"\n"}{end}' \
    | while read -r ns name; do kubectl -n "$ns" delete pod "$name"; done
  ```

- Whichever node is Ready first takes most of the pods (70 / 19 / 14 on 2026-11-08), and the
  scheduler never rebalances running pods. That's harmless: Renovate rollouts and the next Talos
  upgrade's drains spread them again. To even out the multi-replica Longhorn CSI sidecars now:

  ```bash
  kubectl -n longhorn-system rollout restart \
    deploy/csi-attacher deploy/csi-provisioner deploy/csi-resizer deploy/csi-snapshotter
  ```

## UPS and clean shutdown (NUT)

An Eaton 3S850D (850 VA / 510 W) powers the rack: the five nodes, the CSS326 and the NUT server. The aim
is to ride out short power cuts, and to shut the nodes down cleanly in long ones. Tracked in
[#320](https://github.com/dyegoe/homelab/issues/320), which has the measurements and test logs.

> **Status (2027-01-01)**: the automatic shutdown is **off**. The first test with the nodes failed, so
> `nut-monitor` is stopped on the NUT server. Short cuts are covered, but in a long one the nodes run until
> the battery is empty and lose power. Don't start `nut-monitor` before every node has `SHUTDOWNEXIT no`, see
> [Tests and what's still open](#tests-and-whats-still-open).

How a long cut is meant to go:

1. The UPS switches to battery. After 300 s on battery the NUT server sends a forced shutdown (FSD). If
   mains returns before that, the timer is cancelled. A battery at 20% also triggers it. Once the
   shutdown has started, mains returning doesn't stop it.
2. `nut-client` on each node runs `/sbin/poweroff` once, a normal Talos shutdown with a drain.
3. The NUT server waits `FINALDELAY` (600 s) for the nodes, halts, and tells the UPS to switch off its
   outlets 20 s later.
4. When mains is back, the outlets switch on and everything boots by itself (_After Power Loss_ is set to
   _Power On_ in every BIOS).

> **Warning**: `upsmon -c fsd` on the NUT server is not a dry run. It switches off the whole rack, even
> while on mains.

### NUT server (NanoPi R1)

A NanoPi R1 at `172.31.86.20` (Armbian, Debian 13, NUT 2.8.1), connected to the UPS over USB. It lives
outside the cluster because it has to outlast the nodes it shuts down. Its power supply must be on a
**battery-backed** outlet, and its network port on VLAN 86.

Its config files are in `nanopi-r1/`, laid out as on the device. Nothing syncs them automatically: after a
change on either side, use `deploy.sh` (see below). These are the settings that matter in `/etc/nut/`:

| File            | Setting                                    | Why                                                                                    |
| --------------- | ------------------------------------------ | -------------------------------------------------------------------------------------- |
| `nut.conf`      | `MODE=netserver`                           | Serves the nodes over the network                                                      |
| `nut.conf`      | `POWEROFF_WAIT=60`                         | Reboots instead of staying halted if the outlets never lose power                      |
| `ups.conf`      | `driver = usbhid-ups`, `port = auto`       | Section `[eaton]`                                                                      |
| `ups.conf`      | `ondelay = 90`                             | Keeps the outlets off for longer. With the default 30, the NanoPi didn't start again   |
| `upsd.conf`     | `LISTEN 0.0.0.0 3493`                      | Reachable from the nodes                                                               |
| `upsd.users`    | `[admin]` (primary), `[talos]` (secondary) | The nodes log in as `talos`                                                            |
| `upsmon.conf`   | `FINALDELAY 600`                           | Time for the nodes to shut down. A starting value, to adjust after timing a real one   |
| `upsmon.conf`   | `NOTIFYCMD /usr/local/bin/nut-led.sh`      | Sets the LAN LED (solid on mains, blinking on battery), then hands over to `upssched`  |
| `upssched.conf` | `START-TIMER onbatt-shutdown 300`          | On `ONBATT`, cancelled on `ONLINE`. Runs `/usr/local/bin/upssched-cmd.sh` when it ends |

Why `FINALDELAY` is so long: `nut-client` can't skip the node drain
([extensions#1391](https://github.com/siderolabs/extensions/issues/1391), where it took about 6 minutes per
node), and this cluster has PodDisruptionBudgets that block a drain when every node goes down together.

Useful checks:

```bash
ssh dyego@172.31.86.20 'upsc eaton@localhost'      # status (OL = mains, OB = battery), charge, runtime, load
ssh dyego@172.31.86.20 'upsc -c eaton@localhost'   # connected clients
```

**Config files**: `upsd.users.tpl` and `upsmon.conf.tpl` hold 1Password references (items
`homelab-nut-admin` and `homelab-nut-talos` in the `Kubernetes` vault). `deploy.sh` renders them in memory
with `op inject`, so the passwords never reach the disk of the workstation or the terminal.

```bash
nanopi-r1/deploy.sh         # read-only: compares every file with the NanoPi (content, owner, mode)
nanopi-r1/deploy.sh apply   # installs them all, without restarting anything
ssh dyego@172.31.86.20 'sudo systemctl daemon-reload && sudo systemctl restart nut-driver@eaton nut-server nut-monitor'
```

**Rebuilding it**: install Armbian, give it a static DHCP lease for `172.31.86.20`, and set up SSH key
access and passwordless `sudo` for `dyego`. Then `sudo apt install nut`, run `deploy.sh apply`, enable the
LED service (`sudo systemctl enable nanopi-leds`) and reboot. This hasn't been tried from scratch yet.

### NUT clients (the nodes)

Every node runs the [`nut-client`](https://github.com/siderolabs/extensions/tree/main/power/nut-client)
Talos extension, listed in `talos/cluster.yaml`. Its config is an `ExtensionServiceConfig` patch:

- `talos/patches/nut-client.tpl.yaml` is in git and holds a 1Password reference (item `homelab-nut-talos`
  in the `Kubernetes` vault).
- `talos/patches/nut-client.rendered.yaml` is what `talos/cluster.yaml` uses. It holds the real password
  and is gitignored. Render it with `op inject` (see [Omni](#omni-cluster-management)). Without it,
  `omnictl cluster template` commands fail.

`SHUTDOWNEXIT no` in that config matters. By default `upsmon` exits after running `/sbin/poweroff`. The
extension has `restart: always`, so Talos starts it again, it still sees the shutdown signal, and it asks for
another shutdown, which cancels the one in progress
([extensions#1084](https://github.com/siderolabs/extensions/issues/1084), closed without a fix). With
[`SHUTDOWNEXIT no`](https://networkupstools.org/docs/man/upsmon.conf.html) it keeps running, so there is
nothing to restart.

To rotate the password, change it in 1Password, run `nanopi-r1/deploy.sh apply` and restart `nut-server`,
then render again and `sync`.

After a sync, check the service on every node, and that `upsc -c` on the NanoPi lists all five:

```bash
talosctl -n kihnu,muhu,ruhnu,sorgu,vormsi service ext-nut-client
```

### Tests and what's still open

Tested on 2026-12-31, without the nodes: a forced shutdown on battery, with mains returning both after and
before the outlets switched off. In both cases everything started again by itself. The timer was tested
with 15 s: it fires, and it is cancelled when mains returns.

Measured on the real load at 67% charge: 136 W (20%), with an estimated 16-17 minutes of runtime.

**First test with the nodes, 2027-01-01: failed, aborted in time**
([timeline](https://github.com/dyegoe/homelab/issues/320#issuecomment-8286278315)). The shutdown signal came
after 5 minutes, as planned, but `nut-client` kept restarting the shutdown. Four nodes were still on after
almost 14 minutes, and the outlets would have switched off at about 15:30. The battery went from 100% to 43%.
Once the signal was cleared, the last three nodes needed about 6 minutes.

`SHUTDOWNEXIT no` is the fix. It was tested with the same NUT version (2.8.5) in a container, not on the nodes
yet: one `poweroff` call instead of a new one every few seconds, also on low battery and when the NUT server
goes away.

Still open, in this order:

1. Sync `SHUTDOWNEXIT no` to the nodes, then start `nut-monitor` again.
2. Repeat the full unplug test on a full battery. Expected: nodes off 11-12 minutes after the cut, before the
   outlets switch off. Then adjust the timer and `FINALDELAY` if needed.
3. After a full restart, check HTTPS, pending pods and ExternalSecrets. On 2027-01-01 the gateway stayed down
   until the Cilium operator was restarted ([#278](https://github.com/dyegoe/homelab/issues/278)).
4. The goal is to ride out about 30 minutes, which this UPS can't do for the whole rack: at the measured rate
   the battery reaches 20% after roughly 20 minutes. Decide between keeping it as it is, switching the workers
   off early, or a UPS with a larger battery.

## Cluster Upgrades

Talos and Kubernetes versions live in `talos/cluster.yaml` (`talos.version`, `kubernetes.version`)
and upgrade **independently**: bumping one never triggers the other. Renovate opens a PR for each
(see [Renovate](#renovate)); merging it changes nothing on the cluster. The upgrade starts when you
`sync` the template, so you choose when it runs. Use the template, not the Omni UI's upgrade button:
the next sync would revert a UI upgrade.

Both upgrades are mutating cluster operations: per this repo's rule (see `CLAUDE.md`'s "Mutating
actions" section), Claude prepares and diffs, the user runs `sync`.

Before either upgrade:

- Read the release notes, and check the
  [Talos support matrix](https://docs.siderolabs.com/talos/v1.14/getting-started/support-matrix):
  Kubernetes must be supported by the running Talos version. Upgrade Talos first when it isn't.
- Check the open [`talos`](https://github.com/dyegoe/homelab/issues?q=is%3Aissue+is%3Aopen+label%3Atalos)
  and [`known-issue`](https://github.com/dyegoe/homelab/issues?q=is%3Aissue+is%3Aopen+label%3Aknown-issue)
  issues for a recheck trigger the upgrade fires.
- Start from a healthy cluster: every node Ready, every Longhorn volume `healthy`, ArgoCD apps
  Synced/Healthy:

  ```bash
  kubectl get nodes
  kubectl -n longhorn-system get volumes.longhorn.io
  ```

### Upgrading Talos Linux

1. Merge the Renovate PR (or bump `talos.version` by hand), then `git pull`.
2. Review, then start the upgrade:

   ```bash
   omnictl cluster template diff -f talos/cluster.yaml   # only Clusters.spec.talosversion
   omnictl cluster template sync -f talos/cluster.yaml
   ```

3. Watch it. Omni builds the installer image from `talos.version` and the schematic, so there's no
   image to pin. It upgrades one node at a time: cordon and drain, install, reboot through firmware
   (kexec is disabled, see the known issue below), wait for the node to be Ready, then run the
   `longhorn-volumes` healthcheck before the next node.

   ```bash
   omnictl get talosupgradestatus k8s-nodes-ee -o yaml   # phase, current step, healthcheck holds
   kubectl get nodes -o wide -w                           # OS-IMAGE shows the Talos version
   ```

   Two things can hold the upgrade, and both are expected:
   - **Drain**: Omni respects PodDisruptionBudgets with no timeout, including the ones Longhorn puts
     on a node's instance-manager while it holds a volume's last healthy replica
     (`node-drain-policy: block-if-contains-last-replica`). The UI shows "drain timed out" while it
     waits ([omni#3180](https://github.com/siderolabs/omni/issues/3180)).
   - **Healthcheck**: before each next node, `talos/healthchecks/longhorn-volumes.yaml` fails while
     any Longhorn volume is degraded, faulted or mid attach/detach, so the next node waits until
     the previous one's replicas have rebuilt. The step reads `waiting for healthchecks to pass:
"longhorn-volumes": …` with the volume list. Healthchecks gate Talos upgrades only, not
     Kubernetes upgrades or config changes
     ([docs](https://docs.siderolabs.com/omni/cluster-management/gate-talos-upgrades-with-healthchecks)).

4. If a node stays dark for more than ~10 minutes, power-cycle it. etcd keeps quorum with one node
   down, and Omni doesn't move on until that node is healthy. Talos's A/B boot rolls a node back by
   itself if the new kernel fails to boot, but a hang before that needs the power button. A node that
   was power-cycled can stay cordoned: `kubectl uncordon <node>`.
5. Check that every node is on the new version (`kubectl get nodes -o wide`) and
   `omnictl cluster template status -f talos/cluster.yaml` reports ready.

Talos upgrades never touch the Kubernetes version (by design, since Talos v1.0).

#### Known issue (resolved): kexec reboot hung a node during upgrades

By default Talos reboots into a new version via `kexec`, jumping straight from the old kernel to the
new one without going through firmware. During the `v1.14.0` → `v1.14.2` upgrade on 2026-10-12
(`topf upgrade`), `kihnu` kexec'd fine (back and Ready within seconds), but `muhu` never came back:
black screen, no ARP/ping, Talos API unreachable, for ~40 minutes until a hard power-button reset.
It then booted `v1.14.2` cleanly, with no errors in `dmesg`, so the upgrade itself was fine and the
hang happened in the reboot handoff. It happened again on 2026-10-26 in the first Omni-driven
upgrade (`v1.14.4` → `v1.14.5`): `muhu` was upgraded first, dropped off the network, and booted
`v1.14.5` after a power-cycle. The hung boots' own logs were lost (Talos doesn't keep logs from
previous boots), so kexec is the **suspected, not proven** cause. A hang right after kexec with a
black screen is a known failure mode on some firmware/GPU/NIC combinations. The nodes weren't
identical hardware: `kihnu` was then an HP EliteDesk 800 G2 DM 65W (BIOS 02.47), `muhu` the 35W model
(BIOS 02.63), `ruhnu` a Lenovo `10MUS0J600`.

Omni has no equivalent of `--reboot-mode powercycle`, so kexec is now disabled for good with the
`kernel.kexec_load_disabled: "1"` sysctl in `talos/patches/no-kexec.yaml`. Talos treats the
resulting `EPERM` from `kexec_file_load` as "kexec support is disabled via sysctl" and does a normal
firmware reboot instead
([`kexec.go`](https://github.com/siderolabs/talos/blob/v1.14.5/internal/app/machined/pkg/runtime/v1alpha1/bootloader/kexec/kexec.go#L44-L69));
Talos sets the same sysctl itself on GCP because VMs there get stuck on kexec
([`gcp.go`](https://github.com/siderolabs/talos/blob/v1.14.5/internal/app/machined/pkg/runtime/v1alpha1/platform/gcp/gcp.go#L228-L230)).
Every reboot takes a minute or two longer. The sysctl applies live, but Omni applies a pending
upgrade **before** a pending config change on the same machine
([docs](https://docs.siderolabs.com/omni/cluster-management/upgrading-clusters#how-omni-rolls-out-configuration-changes-and-upgrades)),
so never ship a change to that patch in the same sync as a Talos upgrade. Tracked in
[#90](https://github.com/dyegoe/homelab/issues/90) (closed).

### Upgrading Kubernetes

1. Merge the Renovate `kubernetes (Omni)` PR, then `git pull`. It bumps `kubernetes.version` in
   `talos/cluster.yaml`. There's no kubelet pin to keep in step: `talos/patches/node.yaml` uses the
   typed `KubeletConfig` without an `image`, and Omni sets it during the upgrade.
2. Review, then start the upgrade:

   ```bash
   omnictl cluster template diff -f talos/cluster.yaml   # only kubernetesversion
   omnictl cluster template sync -f talos/cluster.yaml
   ```

   Omni pre-pulls the images, updates the control-plane static pods, then the kubelet on each node
   ([docs](https://docs.siderolabs.com/omni/cluster-management/upgrading-clusters#what-happens-during-a-kubernetes-upgrade)).
   No reboots, and the Longhorn healthcheck doesn't apply.

3. Unlike `talosctl upgrade-k8s`, Omni doesn't re-apply the Kubernetes bootstrap manifests. Check the
   cluster's **Bootstrap Manifests** panel in the Omni UI and apply what it shows if it makes sense
   ([docs](https://docs.siderolabs.com/kubernetes-guides/advanced-guides/upgrading-kubernetes#upgrade-kubernetes-on-omni-managed-clusters)).
4. Verify with `kubectl get nodes -o wide` and `kubectl version`. If the bump crosses a recheck
   trigger in an open
   [`known-issue`](https://github.com/dyegoe/homelab/issues?q=is%3Aissue+is%3Aopen+label%3Aknown-issue)
   issue, revisit that item too.

#### Known issue (resolved): Omni's kubelet upgrade patch conflicted with machine.kubelet

**Status: resolved 2026-10-30 by [#175](https://github.com/dyegoe/homelab/pull/175).** Tracked in
[#173](https://github.com/dyegoe/homelab/issues/173) (closed), upstream
[omni#3605](https://github.com/siderolabs/omni/issues/3605). On 2026-10-30, the first Omni-driven
Kubernetes upgrade (`v1.37.1` → `v1.37.2`, #168) updated the control plane and then stopped at
`kihnu: updating kubelet to 1.37.2`. kihnu's `ClusterMachineStatus` showed
`kubelet config is already set in v1alpha1 config (.machine.kubelet)`, and the node kept its last
good config, with the kubelet still on `v1.37.1`. Only kihnu failed because Omni updates kubelets
one node at a time and waits for the cluster to be ready before the next one.

For Talos >= 1.14, Omni sets the kubelet image with a typed `KubeletConfig` document in its
`900-cm-<machine>-kubernetes-upgrade` patch
([omni@edcc256](https://github.com/siderolabs/omni/commit/edcc256921e8be2e60e92cbc6fdd4c61eff25fd1)).
Talos rejects that document whenever `.machine.kubelet` is set at all
([`kubelet.go`](https://github.com/siderolabs/talos/blob/main/pkg/machinery/config/types/k8s/kubelet.go),
`V1Alpha1ConflictValidate`). `talos/patches/node.yaml` still had the legacy block, kept for
Longhorn's `extraMounts` bind mount, which the typed documents don't support
([v1.14 what's new](https://docs.siderolabs.com/talos/v1.14/getting-started/what's-new-in-talos#kubernetes-multi-document-configuration)).

The Sidero maintainers' answer on omni#3605: on Talos 1.14, manage Kubernetes components with the
typed documents only. The fix was to move the kubelet settings to a typed `KubeletConfig` (no image
pin) and to replace `extraMounts` with a `UserVolumeConfig` of `volumeType: directory` named
`longhorn`. Talos always bind-mounts `/var/mnt` into the kubelet
([`kubelet.go`](https://github.com/siderolabs/talos/blob/v1.14.5/internal/app/machined/pkg/system/services/kubelet.go#L169)),
so the extra mount isn't needed, and a `directory` volume stays on the `EPHEMERAL` partition where
`/var/mnt/longhorn` already was. This matches Sidero's
[Longhorn guide](https://docs.siderolabs.com/kubernetes-guides/csi/longhorn#step-1-provision-a-dedicated-disk-with-uservolumeconfig).
After the sync, the stuck upgrade finished on its own (all kubelets on `v1.37.2`), and Longhorn's
`longhorn-disk.cfg` and replica directories were identical before and after on every node. Don't
add legacy v1alpha1 fields for Kubernetes components back.

## GitOps

This cluster is managed via [ArgoCD](https://argo-cd.readthedocs.io/), including its own
installation — ArgoCD manages itself. [Kargo](https://kargo.io/) is installed on top of this for
multi-environment promotion of standalone applications hosted here (e.g. a personal website with
`dev`/`prd` namespaces) — not for the cluster addons below; see [Kargo](#kargo). The website app is
live end-to-end (Warehouse → `dev` auto-promotion → manual `prd` promotion) and is the reference
example for adding further standalone apps.

Principles:

- **App-of-Apps** for the addon bundle (Cilium, observability, etc.) — a small, deliberate
  list. Addons don't need an ApplicationSet generator: there's no per-addon matrix (no dev/prd,
  no per-cluster variance) to expand, just a fixed list a human edits.
- **ApplicationSet** (`argocd/apps-applicationset/applicationset.yaml`, kept in sync from git by
  the `apps-applicationset` `Application` that wraps it — see the table below) for standalone
  hosted apps (the personal website, a couple of side projects). Its git generator turns each
  `apps/<name>/config.json` into one `Application` that installs `charts/tenant`, which in turn
  renders the app's `dev`/`prd` `Application`s plus its Kargo Project/Warehouse/Stages. This _is_
  the dynamic-expansion case ApplicationSet is for: every app needs the same shape, and Kargo
  promotes Freight between the generated `Application`s — see
  [Standalone apps (ApplicationSet)](#standalone-apps-applicationset) below.
- Helm values live in `addons/<app>/helm/values.yaml` — real, standalone YAML — rather than inlined
  as `valuesObject` in the `Application` CRD. Both are equally visible in `git diff`/PR review,
  since the `Application` object is itself git-tracked; the actual hard requirement is **never** a
  wall of imperative `helm --set` flags, which get no diff at all. A standalone file still earns
  its keep on tooling (`helm template`/`helm lint`/`helm diff` work directly against it, no
  extraction needed) and review signal (a values change and `Application`-plumbing change — sync
  policy, `ignoreDifferences`, sync-wave — don't get bundled into the same file/diff) — the same
  structure is also what makes [Renovate](https://docs.renovatebot.com/)'s automated version-bump
  PRs (see `renovate.json`, and [Renovate](#renovate) below) produce a clean, reviewable diff.
- Everything — including ArgoCD's own install — lives in this one repo. No separate
  `homelab-gitops` repo.

### Architecture

```text
argocd/
├── kustomization.yaml       # flat list of top-level Applications, applied once to bootstrap
├── argocd.yaml              # Application: ArgoCD's own installation (self-managed)
├── install/
│   ├── kustomization.yaml      # tracks the upstream install.yaml (pinned tag) as a remote resource
│   ├── appproject-addons.yaml  # AppProject: addons (wildcard-permissive by design)
│   └── appproject-apps.yaml    # AppProject: apps (least-privilege resource whitelist)
├── addons.yaml               # Application: the addon App-of-Apps
├── apps-applicationset.yaml  # Application: self-syncs apps-applicationset/ below
├── apps-applicationset/
│   ├── kustomization.yaml
│   └── applicationset.yaml  # ApplicationSet: one charts/tenant Application per apps/*/config.json
└── addons/
    ├── kustomization.yaml   # lists every addon Application
    ├── cilium.yaml          # Application: Cilium (multi-source: Helm chart + this repo's values)
    └── gateway-crds.yaml    # Application: Gateway API CRDs, sourced directly from the upstream repo

addons/
└── cilium/
    └── helm/
        └── values.yaml      # Cilium Helm values (source of truth, never inlined)

apps/
└── website/                 # one dir per standalone app
    └── config.json          # appName/repoURL/imageURL/onepassword.* - charts/tenant's values, found by the git generator

charts/
└── tenant/                  # Helm chart: <app>-dev/<app>-prd Applications + Kargo Project/Warehouse/Stages
```

Each addon gets an `addons/<app>/helm/values.yaml` — one `helm/` subdirectory per app. That leaves
room for a sibling `addons/<app>/kustomization.yaml` (app-level, not under `helm/`) for any extra
plain manifests the addon needs beyond what the Helm chart renders, combined into the same
`Application` as a third source (see [Adding a new Application](#adding-a-new-application-the-pattern)).

Two `AppProject`s (`argocd/install/appproject-addons.yaml`, `argocd/install/appproject-apps.yaml`,
synced as part of ArgoCD's own self-managed install) separate cluster infra from tenant workloads:

| AppProject | Used by                                                                                                                  | Scope                                                                                                                                                                                                                                                                                                                                                                                           |
| ---------- | ------------------------------------------------------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `addons`   | every `Application` under `argocd/addons/`                                                                               | Wildcard-permissive (`sourceRepos`/`destinations`/resource whitelists all `'*'`) — deliberate: addons legitimately need broad CRD/cluster access and pull from a dozen+ external chart repos, so restricting `sourceRepos` would buy little for real maintenance cost.                                                                                                                          |
| `apps`     | the `apps` `ApplicationSet`'s generated `Application`s, and `charts/tenant`'s own `<app>-dev`/`<app>-prd` `Application`s | Least-privilege: `sourceRepos` stays `'*'` (one repo per app — enumerating would fight the data-driven `config.json` flow; the real protection boundary is each app's own Kargo git-write credential), but `destinations`/`clusterResourceWhitelist`/`namespaceResourceWhitelist` are a real allowlist, derived from what's actually synced and verified against the live cluster, not guessed. |

`argocd`, `addons`, and `apps-applicationset` (the three top-level Applications in the table below)
deliberately stay on the built-in `default` project — they're foundational bootstrap scaffolding,
not an addon or a tenant app themselves.

There is no separate "root" `Application`. `argocd/kustomization.yaml` is applied directly, once,
and produces three top-level, self-syncing `Application`s:

| Resource                            | Sync wave | Source                       | Purpose                                                                                                                                                                                         |
| ----------------------------------- | --------- | ---------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `argocd` (Application)              | `-10`     | `argocd/install`             | ArgoCD manages its own installation/upgrades                                                                                                                                                    |
| `addons` (Application)              | `-9`      | `argocd/addons`              | App-of-Apps: owns every addon `Application` (e.g. `cilium`)                                                                                                                                     |
| `apps-applicationset` (Application) | `-9`      | `argocd/apps-applicationset` | Self-syncs the `apps` `ApplicationSet` object itself, so edits to its matrix/template (not just new `apps/*/config.json` files) reconcile from git without a manual `kubectl apply` — see below |

All three run with `syncPolicy.automated: {prune: true, selfHeal: true}` — once bootstrapped,
upgrading ArgoCD, adding/changing an addon, or changing how standalone apps are generated is a git
commit, not a `kubectl`/`helm` command.

`apps-applicationset` in turn manages one `ApplicationSet` named `apps`
(`argocd/apps-applicationset/applicationset.yaml`), which generates one `Application` per
standalone app (`website`, `helloworld`, ...) — the outer, `charts/tenant`-sourced one that renders
that app's `-dev`/`-prd` pair — see
[Standalone apps (ApplicationSet)](#standalone-apps-applicationset) below. This wrapper exists
because the `ApplicationSet`'s **git generator** only refreshes the _parameters_ it iterates over
(new `apps/*/config.json` files) — the generator polls GitHub on its own. The `ApplicationSet`'s
own template/spec is a separate concern: it's whatever was last applied to the live object, so
without `apps-applicationset` wrapping it, changing the template itself (its `sources`,
`destination`, `syncPolicy`, etc.) would silently do nothing until someone thought to re-run
`kubectl apply -k argocd/ --server-side` by hand.

### Bootstrap (from zero)

Two phases: a one-time **imperative** install to get ArgoCD running at all (it has to exist before
it can manage itself), then handing over to GitOps.

**Day 0 — imperative, one-time:**

Before any of this, create the 1Password item the repo credential is sourced from — vault `Kubernetes`:

- Type: **Login**
- Name: `homelab-gh-pat-argocd-homelab`
- Username: `dyegoe`
- Password: a GitHub fine-grained PAT, scoped read-only to this repo
- Add a new `text` field named `url`, value `https://github.com/dyegoe/homelab.git`
- Add a new `text` field named `type`, value `git`

**Do not** rename/reuse the item's built-in `website` field for `url` — add `url` as a genuine new
`text` field instead. External Secrets Operator's `onepasswordSDK` provider (see
[External Secrets Operator](#external-secrets-operator)) only reads an item's custom `Fields[]`; it
silently ignores the built-in URLs/Notes/Sections blocks, so a value stored in the built-in website
widget never reaches the generated Secret at all. This exact mistake broke ArgoCD's own repo
credential for real on 2026-08-29 during the 1Password-Operator→ESO migration — see
[Known gotcha: URLs, Notes, and Sections aren't extracted](#known-gotcha-urls-notes-and-sections-arent-extracted).

The Login item's built-in `username`/`password` fields plus the two custom fields (`url`, `type`) map
1:1 onto the four keys ArgoCD's repo Secret needs below — and again later, unchanged, once this Secret
is handed off to External Secrets Operator (see
[Migrating a bootstrap secret to External Secrets Operator](#migrating-a-bootstrap-secret-to-external-secrets-operator)).

```bash
# Namespace for ArgoCD
kubectl create namespace argocd

# Repo access credentials (used by ArgoCD's repo-server; scope the PAT to this repo, read-only)
kubectl -n argocd create secret generic repo-homelab \
  --from-literal=type=git \
  --from-literal=url=https://github.com/dyegoe/homelab.git \
  --from-literal=username=dyegoe \
  --from-literal=password=$(op item get "homelab-gh-pat-argocd-homelab" --fields password --reveal)
kubectl -n argocd label secret repo-homelab argocd.argoproj.io/secret-type=repository

# Install ArgoCD at the tag pinned in argocd/install/kustomization.yaml (Renovate keeps that pin current)
ARGOCD_TAG=$(grep -o 'argo-cd/v[0-9.]*' argocd/install/kustomization.yaml | cut -d/ -f2)
kubectl -n argocd apply -f https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_TAG}/manifests/install.yaml --server-side --force-conflicts
kubectl -n argocd rollout status deployment argocd-server

# Initial admin password — delete the argocd-initial-admin-secret once access/SSO is confirmed
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo

# UI access
kubectl -n argocd port-forward svc/argocd-server 8080:443
```

**Day 1 — hand over to GitOps:**

```bash
kubectl apply -k argocd/ --server-side
```

This applies the three top-level `Application` objects described above. From this point on:

- **Never re-run the imperative `install.yaml` apply again.** Upgrading ArgoCD is done by bumping
  the pinned tag in `argocd/install/kustomization.yaml` and pushing.
- **Never `helm install`/`helm upgrade` an addon by hand again** once it's under an `Application` —
  edit its values file and push instead.
- The first sync of `argocd.yaml` may show a field-manager conflict — the running install was
  applied imperatively with `kubectl --server-side --force-conflicts`, a different field manager
  than ArgoCD's own controller takes over with. Expected on this first handover, not a bug.

### Adding a new Application (the pattern)

Every addon follows the same shape:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: <app-name>
  namespace: argocd
  annotations:
    argocd.argoproj.io/sync-wave: "<wave>" # negative = earlier; foundational addons (CNI, CSI) go first
  finalizers:
    - resources-finalizer.argocd.argoproj.io # cascade-delete on Application deletion
spec:
  project: addons
  sources:
    - repoURL: <helm-repo-or-oci-url>
      chart: <chart-name>
      targetRevision: <pinned-chart-version> # always pin — never `*` or a floating tag
      helm:
        releaseName: <app-name>
        valueFiles:
          - $values/addons/<app-name>/helm/values.yaml
    # Source to provide references for Helm values
    - repoURL: https://github.com/dyegoe/homelab.git
      targetRevision: main
      ref: values
    # Source to provide references for Kustomize bases
    - repoURL: https://github.com/dyegoe/homelab.git
      targetRevision: main
      path: addons/<app-name>
  destination:
    server: https://kubernetes.default.svc
    namespace: <target-namespace>
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - ServerSideApply=true
      - CreateNamespace=true
    retry:
      limit: 5
      backoff:
        duration: 5s
        factor: 2
        maxDuration: 3m
  ignoreDifferences:
    - group: apiextensions.k8s.io
      kind: CustomResourceDefinition
      jsonPointers:
        - /spec/conversion/webhook/clientConfig/caBundle
```

Steps:

1. `addons/<app-name>/helm/values.yaml` — the Helm values, as real YAML.
2. `argocd/addons/<app-name>.yaml` — the `Application`, from the template above.
3. Add `<app-name>.yaml` to `argocd/addons/kustomization.yaml`'s `resources`.
4. Commit and push. `addons` (wave `-9`) picks up the new child `Application` automatically.

For a plain-manifest addition (no Helm chart involved, or extra manifests alongside a chart — e.g.
`gateway-crds`, or Cilium's BGP/LoadBalancerIPPool/HTTPRoute resources), point a source straight at
the upstream repo's manifest directory when one exists (`gateway-crds.yaml` sources
`kubernetes-sigs/gateway-api`'s `config/crd/experimental` path directly — no local mirror needed),
or add an `addons/<app-name>/kustomization.yaml` in this repo for manifests you own yourself. Either
way it's just another entry in the same `Application`'s `sources` list — no `ref`, since only the
values-reference source needs that.

### Adopting existing (non-GitOps) resources

If software is already running from a manual `helm install`/`kubectl apply` (as Cilium was, before
this pattern existed): **do not** set `syncPolicy.automated` on its first commit. Push it with
automation off, sync once manually (`argocd app sync <name>`, or via the UI), and confirm the diff
is empty or exactly what's expected — _before_ enabling `automated: {prune: true, selfHeal: true}`
in a follow-up commit. This is the guardrail that would have caught the incident that motivated
this whole approach: a wrong Cilium value shipped via a raw `--set` flag and took an hour to
diagnose, because nothing rendered a reviewable diff before it reached the cluster.

### Standalone apps (ApplicationSet)

`argocd/apps-applicationset/applicationset.yaml` is an `ApplicationSet` named `apps` with a single
Git **`files`** generator globbing `apps/*/config.json`. Each matching file becomes one set of
template parameters, so apps are discovered from the repo tree instead of being hardcoded in the
`ApplicationSet` — adding an app never means editing it.

Each generated `Application` is named after the app (`website`, `helloworld`, ...) and installs
**`charts/tenant`** from this repo, passing the `config.json` contents through as Helm values. That
chart is where the per-environment shape lives: it renders the `<app>-dev`/`<app>-prd` ArgoCD
`Application`s (each sourced from `deploy/overlays/<env>` in the app's own repo — this repo owns no
manifests on the app's behalf), the Kargo `Project`/`Warehouse`/`Stage`s that promote between them,
and the `ExternalSecret`s for the credentials involved. Environments are a platform concept, fixed
to `dev` and `prd` inside the chart, not something an app chooses.
`kargo.akuity.io/authorized-stage` on each per-env `Application` delegates its sync authority to
the matching Kargo `Stage` — see [Kargo](#kargo).

Two deliberate deviations from the addon pattern:

- The generated `Application` sets `CreateNamespace=false`: the app's namespaces are owned by its
  Kargo `Project`, so ArgoCD must not race it.
- Helm values are passed inline via `valuesObject` — the one place in this repo that does so.
  They aren't hand-written values, they're `config.json` mechanically forwarded, so the
  "values live in a reviewable file" rule is still satisfied by `config.json` itself.

The `ApplicationSet` object itself is kept in sync from git by the self-syncing
`apps-applicationset` `Application` (source: `argocd/apps-applicationset/`) — see the table in
[Architecture](#architecture) above. Without that wrapper, editing this `ApplicationSet`'s
generator/template would require a manual `kubectl apply -k argocd/ --server-side` to take
effect, since the git generator only refreshes the _parameters_ it iterates over, not the
`ApplicationSet`'s own spec.

Adding an app is one `config.json` plus the 1Password items it references — the full steps are under
[Adding a new standalone app via Kargo](#adding-a-new-standalone-app-via-kargo).

### Current Applications

| Application                     | Sync wave | Automated | Notes                                                                                                                                                                            |
| ------------------------------- | --------- | --------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `argocd`                        | `-10`     | yes       | Self-managed ArgoCD install                                                                                                                                                      |
| `addons`                        | `-9`      | yes       | App-of-Apps parent                                                                                                                                                               |
| `apps-applicationset`           | `-9`      | yes       | Self-syncs the `apps` `ApplicationSet` object — see [Standalone apps (ApplicationSet)](#standalone-apps-applicationset)                                                          |
| `gateway-crds`                  | `-8`      | yes       | Gateway API CRDs, sourced directly from `kubernetes-sigs/gateway-api`'s `config/crd/experimental` path                                                                           |
| `snapshot-crds`                 | `-8`      | yes       | CSI volume snapshot CRDs                                                                                                                                                         |
| `prometheus-operator-crds`      | `-8`      | yes       | Prometheus Operator CRDs only, split from `kube-prometheus-stack` so every other addon's `ServiceMonitor` renders regardless of sync order (see [Observability](#observability)) |
| `cilium`                        | `-7`      | yes       | Adopted from the manual install described above (see [Adopting existing (non-GitOps) resources](#adopting-existing-non-gitops-resources))                                        |
| `kubelet-serving-cert-approver` | `-6`      | yes       |                                                                                                                                                                                  |
| `metrics-server`                | `-6`      | yes       |                                                                                                                                                                                  |
| `sealed-secrets`                | `-6`      | yes       |                                                                                                                                                                                  |
| `reloader`                      | `-5`      | yes       | Restarts Deployments annotated `reloader.stakater.com/auto: "true"` when a referenced Secret/ConfigMap changes — see [External Secrets Operator](#external-secrets-operator)     |
| `external-secrets`              | `-5`      | yes       | See [External Secrets Operator](#external-secrets-operator)                                                                                                                      |
| `cert-manager`                  | `-4`      | yes       |                                                                                                                                                                                  |
| `cloudflared`                   | `-4`      | yes       |                                                                                                                                                                                  |
| `external-dns`                  | `-4`      | yes       |                                                                                                                                                                                  |
| `gateway`                       | `-3`      | yes       |                                                                                                                                                                                  |
| `longhorn`                      | `-2`      | yes       |                                                                                                                                                                                  |
| `kube-prometheus-stack`         | `-1`      | yes       | After `longhorn` - Prometheus/Grafana persistence needs a working storage class                                                                                                  |
| `loki`                          | `-1`      | yes       | Same storage dependency as above                                                                                                                                                 |
| `argo-rollouts`                 | `-1`      | yes       | Progressive-delivery controller for tenant apps' `Rollout` resources — see the `rollouts-pod-template-hash` `ignoreDifferences` note under [Kargo](#kargo)                       |
| `alloy`                         | `0`       | yes       | Log shipping - pods via the Kubernetes API, Talos's own logs via a LoadBalancer Service                                                                                          |
| `cloudnative-pg`                | `0`       | yes       | CloudNativePG Postgres operator (`cnpg-system` namespace) - webhook `caBundle` is self-managed by the operator at runtime, so it's excluded via `ignoreDifferences`              |
| `omni-backup-check`             | `0`       | yes       | CronJob that fails (→ `KubeJobFailed`) when Omni's etcd backups stop landing in R2 — see [Etcd backups](#etcd-backups)                                                           |
| `plugin-barman-cloud`           | `1`       | yes       | CNPG-I Barman Cloud backup plugin (`cnpg-system`) - after `cloudnative-pg` (needs its CRDs) and `cert-manager` (chart creates an `Issuer` + mTLS `Certificate`s)                 |
| `remote-herdr`                  | `0`       | yes       | SSH-reachable herdr and Claude Code sessions — see [Remote herdr sessions](#remote-herdr-sessions)                                                                               |
| `snmp-exporter`                 | `0`       | yes       | snmp_exporter polling the MikroTik routers (SNMPv3) and switch (SNMPv2c) on VLAN 85, one ServiceMonitor per device (`monitoring`)                                                |
| `kargo`                         | `1`       | yes       | Platform; the hosted apps (`website`, `helloworld`, `catering-calculator`) are provisioned via `charts/tenant` — see [Kargo](#kargo)                                             |

### Renovate

Installed (as the [Renovate GitHub App](https://github.com/apps/renovate) on this repo — no
in-repo workflow needed) and configured via `renovate.json` at the repo root. It opens PRs for:

- Addon chart bumps — Renovate's built-in `argocd` manager reads `targetRevision` out of the
  `Application` manifests under `argocd/`.
- The pinned ArgoCD install tag in `argocd/install/kustomization.yaml` — a `customManagers` regex
  rule tracks the `argoproj/argo-cd` GitHub releases and bumps the `raw.githubusercontent.com`
  tag in the remote-resource URL.
- Plain-manifest image tags (an addon with no Helm chart at all, e.g. `cloudflared`'s
  `addons/cloudflared/deployment-cloudflared.yaml`) — the `kubernetes` manager, scoped to
  `addons/**/deployment*.yaml` and `addons/**/cronjob*.yaml`. It ships with no default file match, so each such addon needs its
  path added explicitly (see `renovate.json`).
- Talos and Kubernetes versions in the Omni cluster template (`talos/cluster.yaml`) and the images
  under `talos/` — `customManagers` regex rules. `talos.version` tracks `siderolabs/talos` GitHub
  releases; `kubernetes.version` tracks Sidero's `ghcr.io/siderolabs/kubelet` tags and lands as a
  `kubernetes (Omni)` PR. Merging doesn't upgrade anything: the upgrade runs when the template is
  synced (see
  [Cluster Upgrades](#cluster-upgrades)). Kubernetes patches get their own PR
  (`separateMinorPatch`), so a new minor can stay open until the running Talos version supports it
  without hiding patches for the current one. Kubernetes 1.38 is waiting for Talos 1.15:
  [#315](https://github.com/dyegoe/homelab/issues/315).

`extends: ["config:recommended"]` — no automerge, so every bump still lands as a normal PR to
review and merge by hand, same as the manual bumps this replaces.

**Dashboard:** [developer.mend.io/github/dyegoe/homelab](https://developer.mend.io/github/dyegoe/homelab)
— Mend's view of open/pending updates, independent of digging through PRs or branches in GitHub.

### Kargo

The platform itself is installed as an addon (`argocd/addons/kargo.yaml`, sync-wave `1` — after
`external-secrets`, `cert-manager`, and `gateway`, which it depends on). Each standalone app hosted on
this cluster gets a `dev` and `prd` namespace/Stage, provisioned from the reusable `charts/tenant`
Helm chart (see [Adding a new standalone app via Kargo](#adding-a-new-standalone-app-via-kargo)
below) — the personal website (`apps/website/`) was the first app and is the reference example, live
end-to-end since 2026-08-25; `helloworld` and `catering-calculator` followed through the same chart. A Warehouse watches the app's image tags, Freight flows through a `dev`
Stage automatically, then a deliberate, manual approval (Kargo dashboard or `kargo promote`)
promotes the same Freight to `prd`. Promotion itself is a direct git commit + push to the app repo's
`main` (a `kustomize-set-image` step rewriting `deploy/overlays/{dev,prd}/kustomization.yaml`,
followed by an ArgoCD sync trigger) — not `hydrateTo`/a review-branch PR flow. This is genuine
multi-environment promotion, since each app actually has separate dev/prd environments to promote
between.

**Not used for the cluster addons** in `argocd/addons/` — there's a single cluster and no dev/prd
split for infra, so there's nothing to promote between; a chart-version bump there already gets a
reviewable diff via a normal git PR, which is the same thing Kargo's rendered-manifest review would
add. Addon version bumps are automated via [Renovate](#renovate) instead, which opens that same
kind of reviewable PR.

### Adding a new standalone app via Kargo

`charts/tenant` is the reusable Helm chart — it creates the app's Kargo `Project`/`ProjectConfig`,
its `dev`/`prd` `Warehouse`/`Stage`s, the `kargo-repo-auth`/`kargo-image-auth` `ExternalSecret`s,
an `argocd-repo-auth` `ExternalSecret` if the app's own repo is private, and (mirroring what
`apps-applicationset` would otherwise generate per app — see
[Standalone apps (ApplicationSet)](#standalone-apps-applicationset)) the `<app>-dev`/`<app>-prd`
ArgoCD `Application`s themselves — all governed by the `apps` `AppProject` by default (see
[Architecture](#architecture)). `apps/website/` is the reference instance; treat it as the example
to copy.

**In this repo:**

1. `apps/<app-name>/config.json` — `appName`, `repoURL`, `imageURL`, and `onepassword.gitItem`
   (+ `imageItem` if the image registry is private, `argocdRepoItem` if the app's own repo
   is private, and `argocdProject` if this app should land in an ArgoCD `AppProject` other than
   `apps` — see [Architecture](#architecture)). Each `*Item` value is a 1Password item **title**
   (not a full `vaults/.../items/...` path — the vault is already fixed on the cluster-wide
   `ClusterSecretStore`, see [External Secrets Operator](#external-secrets-operator)). See
   `charts/tenant/values.schema.json` for the full shape and `apps/website/config.json` for a real
   example.
2. Create the 1Password items the config references — same External-Secrets-Operator pattern as
   everywhere else in this repo, see [External Secrets Operator](#external-secrets-operator):
   - `gitItem` — git read/write credential for Kargo's promotion commits.
   - `imageItem` — image-registry pull credential, if the image is private.
   - `argocdRepoItem` — git read credential for ArgoCD's repo-server to read
     `deploy/overlays/{dev,prd}` from the app's own repo, if that repo is private. Needs the same
     field shape as the ArgoCD repo secret described in
     [Rotating the ArgoCD repo credential](#rotating-the-argocd-repo-credential): `type` (`git`),
     `url` (matching `repoURL`), `username`, `password` — `url` **must** be a genuine custom `text`
     field, not the item's built-in website widget, or it silently won't sync (see
     [Known gotcha: URLs, Notes, and Sections aren't extracted](#known-gotcha-urls-notes-and-sections-arent-extracted)).
3. Commit and push — `charts/tenant` (surfaced the same way as any other app-of-apps child) picks it
   up and provisions everything above.

**Skip `argocdRepoItem` entirely for a public app repo** — `apps/helloworld/` is the reference
example of that case.

**In the app's own repo** (see `dyegoe/website`'s `deploy/README.md` and `RELEASING.md` for the
fully-worked example):

1. `deploy/base/` (Deployment/Service/whatever the app needs) + `deploy/overlays/{dev,prd}/`
   (Kustomize overlays — Kargo's promotion step rewrites each overlay's `kustomization.yaml`
   `images:` block, so don't hand-maintain comments/formatting there, they won't survive).
2. A release pipeline that publishes a **semver image tag**, optionally `v`-prefixed (e.g. `0.3.0`
   or `v0.3.0`), no other characters, on every real release — see the Warehouse gotcha below for
   why the tag shape matters. Conventional Commits + commitizen (as `dyegoe/website` does) is one
   way to get this for free; any pipeline that produces a clean semver tag works.
3. **Scope that pipeline's build trigger away from `deploy/overlays/**`.** Kargo's own promotion
   commits land on the same `main` branch the app's CI watches — without a path filter excluding
   `deploy/overlays/**`, every promotion commit triggers a new build → new image → new promotion,
   forever. This happened for real building the website app (2026-08-25) — see `ci.yaml`'s `paths:`
   filter there for the fix.

**Gotchas accumulated building the website app** — read before touching `charts/tenant/templates/`:

- **Numeric-looking image tags need `quote()`.** `stages.yaml`'s `kustomize-set-image` step sets
  `tag: ${{ quote(imageFrom(vars.imageURL).Tag) }}`, not a bare `${{ imageFrom(...).Tag }}`. A tag
  like `0.1` is valid YAML float syntax — without `quote()`, Kargo's expression engine hands the
  `kustomize-set-image` step a JSON number instead of a string, and it fails with
  `images.0.tag: Invalid type. Expected: string, given: number`.
- **`argocd-update`'s `desiredRevision` is intentionally omitted** from `stages.yaml`'s promotion
  steps. Setting it (e.g. `${{ outputs.push.commit }}`) registers a Stage health check that requires
  the app's ArgoCD `Application` to be observably synced to that _exact_ commit. Since `dev` and
  `prd` both write to the _same_ `main` branch (in their own distinct overlay paths, so no merge
  conflicts — just a shared ref), a promotion to either Stage advances `main` out from under the
  other Stage's already-recorded exact-commit expectation, flipping it `Unhealthy` until it next
  promotes. Leaving `desiredRevision` unset makes the health check a no-op (an empty desired
  revision is skipped, confirmed against Kargo `v1.11.2` source — the docs text about it being
  "determined by Freight" doesn't hold for a git-write-back promotion like this one). Don't add it
  back without first giving `dev`/`prd` separate branches or otherwise decoupling what each
  `Application`'s `targetRevision` tracks.
- **Warehouse image selection: `SemVer`, not `NewestBuild`.** `NewestBuild` picks whichever tag the
  registry lists first for the newest-pushed digest, with no preference for a semver tag over a
  `main`/`sha-<sha>` CI tag sharing the same digest — it was effectively arbitrary which tag won.
  `warehouse.yaml` uses `imageSelectionStrategy: SemVer` with `strictSemvers: true` and
  `allowTagsRegexes: ["^v?\d+\.\d+\.\d+$"]` so only a release tag (`X.Y.Z`, optionally `v`-prefixed)
  is ever considered. Kargo's underlying semver library treats the `v` prefix as optional, so
  `strictSemvers` applies the same either way — no special-casing needed per app.
- **CI publishing multiple tags per image is fine** (e.g. `main`, `sha-<sha>`, and the semver tag all
  on the same digest, as `dyegoe/website`'s `ci.yaml` does) as long as the Warehouse's
  `allowTagsRegexes` excludes everything but the one you want Kargo to track.
- **The `kargo.akuity.io/authorized-stage` annotation (`charts/tenant/templates/application.yaml`)
  is not Kubernetes RBAC** — it's a check Kargo's own controller code makes in-process before
  patching an ArgoCD `Application`, layered on top of whatever raw RBAC the `kargo-controller`
  ServiceAccount holds (see [Kargo's ArgoCD integration
  docs](https://docs.kargo.io/user-guide/how-to-guides/argo-cd-integration)). By default the
  chart's `kargo-controller-argocd` `ClusterRole`/`ClusterRoleBinding` grants
  `get/list/patch/watch` on `argoproj.io/Application` **cluster-wide** because the controller's
  Application cache watches every namespace by default (`cache.Options{}` in
  `cmd/controlplane/controller.go`). `addons/kargo/helm/values.yaml` sets
  `controller.argocd.watchArgocdNamespaceOnly: true`, which switches that cache to
  `DefaultNamespaces: {argocd: {}}` — a genuinely namespaced watch — and the chart automatically
  swaps in a namespace-scoped `Role`/`RoleBinding` (`charts/kargo/templates/argocd/role.yaml`) in
  place of the `ClusterRole`. **A hand-written namespaced `Role` alone does NOT work** without this
  flag: Kubernetes RBAC can never authorize a cluster-scoped `LIST`/`WATCH` call via any `Role`, no
  matter the `RoleBinding` — this exact mistake broke the `website` `dev` promotion for freight
  `0.6.0` on 2026-08-26 (the `argocd-update` step's `client.Get()` blocked on a cache that could
  never finish its initial sync, timing out after 5m). The chart's own doc note on this flag
  ("should usually be left false") is about older Argo CD versions / Applications living outside
  Argo CD's own namespace — every `Application` in this cluster lives in the `argocd` namespace by
  design (see [Architecture](#architecture)), so that caveat doesn't apply here.

**Chart:** `oci://ghcr.io/akuity/kargo-charts/kargo`, pinned in `argocd/addons/kargo.yaml`. CRDs
(`Warehouse`/`Stage`/`Project`/...) are bundled in the chart itself — unlike
`prometheus-operator-crds`, nothing else in this cluster needs them early, so no separate CRD-only
Application was needed.

**Admin login:** `api.secret.name: kargo-admin` in `addons/kargo/helm/values.yaml` points at a Secret
materialized by `addons/kargo/externalsecret-kargo-admin.yaml` (same External-Secrets-Operator
pattern as Grafana/cloudflared/the ArgoCD repo credential — see
[External Secrets Operator](#external-secrets-operator)), rather than inlining
`api.adminAccount.passwordHash`/`tokenSigningKey` in git. One-time setup, since this repo never runs
cluster-mutating or 1Password-mutating commands on your behalf:

1. Generate a password, its bcrypt hash, and a token signing key (same recipe as
   [Kargo's own install docs](https://docs.kargo.io/operator-guide/basic-installation)):

   ```bash
   pass=$(openssl rand -base64 48 | tr -d "=+/" | head -c 32)
   hashed_pass=$(htpasswd -bnBC 10 "" "$pass" | tr -d ':\n')
   signing_key=$(openssl rand -base64 48 | tr -d "=+/" | head -c 32)
   echo "password: $pass"
   echo "hash: $hashed_pass"
   echo "signing key: $signing_key"
   ```

2. Create a 1Password item at vault `Kubernetes`, named `homelab-kargo-admin`, with three custom
   `text`/`password` fields (field **labels** become Secret keys verbatim, same as the Telegram bot
   token item — see [External Secrets Operator](#external-secrets-operator)):
   - `ADMIN_ACCOUNT_PASSWORD_HASH` → `$hashed_pass`
   - `ADMIN_ACCOUNT_TOKEN_SIGNING_KEY` → `$signing_key`
   - a field for the plaintext `$pass` too (e.g. `admin-password-plaintext`) — only Kargo's UI login
     needs it, but Kargo itself never sees the plaintext, so it has to be saved somewhere or it's
     lost.

3. Sync `kargo` in ArgoCD (or wait for auto-sync) and log in to `https://kargo.nodes.ee` with
   username `admin` and the plaintext password from step 2.

**UI access:** `addons/kargo/httproute-kargo.yaml` (+ `httproute-kargo-redirect.yaml` for the
`http→https` redirect) route `kargo.nodes.ee` through the same central Gateway (`addons/gateway`) as
Grafana/Prometheus — `api.tls.enabled: false` + `api.tls.terminatedUpstream: true` in
`addons/kargo/helm/values.yaml` because the Gateway terminates TLS with the shared `*.nodes.ee`
wildcard cert, not Kargo's own self-signed one. Confirmed via `helm template` before committing:
the `kargo-api` Service listens on port `80`, matching the HTTPRoute's `backendRefs`.

**Metrics/dashboard:** `controller`/`managementController`/`webhooksServer` have Prometheus metrics

- `ServiceMonitor` enabled in `addons/kargo/helm/values.yaml` (`api`/`garbageCollector` have no metrics
  support in the chart). See [Metrics dashboards](#metrics-dashboards) for what
  `addons/kargo/dashboards/kargo-controllers.json` covers and the gap around business-level metrics.

### Rotating the ArgoCD repo credential

`argocd/repo-gh-dyegoe-homelab` holds the GitHub fine-grained PAT ArgoCD uses to read this repository.
It started as a plain imperative Secret at [Bootstrap ArgoCD](#bootstrap-from-zero) — the
chicken-and-egg credential that has to exist before ArgoCD can sync anything, including External
Secrets Operator itself. Once ESO was up, it took over managing this Secret via an `ExternalSecret`
(`argocd/install/externalsecret-github-dyegoe-homelab.yaml`; see
[Migrating a bootstrap secret to External Secrets Operator](#migrating-a-bootstrap-secret-to-external-secrets-operator)
for how that migration was done) — rotation is no longer a manual `kubectl patch`.

**Source of truth:** 1Password item `homelab-gh-pat-argocd-homelab` (vault `Kubernetes`), field
`password`. Rotate roughly every 30-90 days as best practice.

**To rotate:** update the `password` field on that 1Password item with the new PAT. ESO reconciles the
`repo-gh-dyegoe-homelab` Secret from the item on its `refreshInterval` (`24h` on this `ExternalSecret`)
— no `kubectl` required, but to force it immediately instead of waiting:

```bash
kubectl -n argocd annotate externalsecret repo-gh-dyegoe-homelab force-sync=$(date +%s) --overwrite
argocd repo get --refresh hard https://github.com/dyegoe/homelab.git   # STATUS should be Successful
argocd app list | awk 'NR==1 || /Unknown|ComparisonError/'             # should be empty after a refresh
```

If apps are still showing stale `ComparisonError`, refresh them (`argocd app get <name> --refresh`) — the
auto-sync loop also picks up the new credential within a few minutes.

**Manual fallback only works if ESO itself is down** (controller crash-looping, `ClusterSecretStore`
not `Valid`, etc.) — confirmed the hard way on 2026-08-29: if ESO is up but reconciling, it watches
Secrets it owns and reverts a manual edit almost immediately (well inside a minute, not on the
`refreshInterval`), so a plain `kubectl patch`/`edit` against a healthy ESO does nothing useful. Check
`kubectl get clustersecretstore onepassword` and `kubectl -n external-secrets get pods` first. If ESO
really is down:

```bash
kubectl -n argocd patch secret repo-gh-dyegoe-homelab \
  --type=merge \
  -p "{\"stringData\":{\"password\":\"$(op item get 'homelab-gh-pat-argocd-homelab' --fields password --reveal)\"}}"
```

### Forcing an immediate refresh (GitHub webhook)

Both the `apps` `ApplicationSet`'s git generator (`argocd/apps-applicationset/applicationset.yaml`,
globbing `apps/*/config.json`) and ArgoCD's normal `Application` polling only notice a repo change
on the controller's default poll interval (~3 min). Rather than wait on that, ArgoCD accepts a
GitHub push webhook at `/api/webhook` that triggers an immediate refresh for any
`Application`/`ApplicationSet` whose `repoURL` matches the payload — without exposing the rest of
ArgoCD: the UI stays reachable only via the internal `argocd.nodes.ee` route
([Bootstrap](#bootstrap-from-zero)), never tunneled to the internet.

**Cloudflare Tunnel (manual, dashboard-only — not tracked in git):** in the Cloudflare Zero Trust
dashboard, on the existing homelab tunnel (`addons/cloudflared`), add a new **Public Hostname**:

- Hostname: `maya.nodes.ee`
- Path: `/api/webhook`
- Service: `http://argocd-server.argocd.svc.cluster.local:80`

This targets the `argocd-server` Service directly, bypassing the internal Gateway/HTTPRoute
entirely — any other path requested on `maya.nodes.ee` falls through to the tunnel's catch-all and
never reaches ArgoCD.

**Webhook secret** — lives only in the live `argocd-secret` (key `webhook.github.secret`), never in
git. This is a live plaintext value used to verify GitHub's HMAC signature, the same category as
ArgoCD's own admin password/signing key which also never appear in the repo, so it's patched
directly:

```bash
WEBHOOK_SECRET=$(openssl rand -hex 20)
kubectl -n argocd patch secret argocd-secret \
  --type merge \
  -p "{\"stringData\":{\"webhook.github.secret\":\"$WEBHOOK_SECRET\"}}"
echo "$WEBHOOK_SECRET"   # copy for the GitHub webhook config below — not saved anywhere else
```

ArgoCD's settings manager watches `argocd-secret` and picks this up live, no restart required. If
it ever needs re-establishing (secret rotated, cluster rebuilt), just repeat this step with a new
value and update the GitHub webhook's secret to match.

**GitHub webhook** (repo → Settings → Webhooks → Add webhook):

- Payload URL: `https://maya.nodes.ee/api/webhook`
- Content type: `application/json`
- Secret: the value generated above
- Events: "Just the push event"

**Verify:** push a change to `apps/*/config.json` (or any tracked path) and confirm the
corresponding `Application`/`ApplicationSet` reconciles within seconds instead of minutes.

## Advanced Networking

Cilium's BGP control plane (`CiliumBGPClusterConfig`/`CiliumBGPPeerConfig`/`CiliumBGPAdvertisement` in
`addons/cilium/`) peers with the Mikrotik router below to advertise `CiliumLoadBalancerIPPool` IPs directly,
instead of relying on L2 announcements. Confirmed live and working — see the **Cilium BGP** Grafana
dashboard ([Metrics dashboards](#metrics-dashboards)) for session state, advertised/received routes per
node.

### Mikrotik BGP configuration

```routeros
/routing/bgp/instance/add name=k8s as=64512 router-id=172.31.86.1
/routing/bgp/template/add name=k8s as=64512 afi=ip
/routing/bgp/connection/add name=k8s instance=k8s remote.address=172.31.86.0/24 remote.as=64512 local.address=172.31.86.1 local.role=ibgp listen=yes routing-table=main templates=k8s as=64512 afi=ip
```

## External Secrets Operator

Migrated from a dedicated 1Password Operator (native `OnePasswordItem` CRD + a self-hosted 1Password
Connect server) on 2026-08-28/29 — the driver was learning value, not a functional gap. The Operator
(`addons/onepassword/`, its Connect server, and the `onepassworditems.onepassword.com` CRD) is fully
removed as of 2026-08-29; every secret in this cluster, including the `ghcr-pull` image-pull secrets
in the `dyegoe/website`/`dyegoe/catering-calculator` app repos, now goes through ESO.
[External Secrets Operator](https://external-secrets.io/) (ESO) is the vendor-neutral,
`ExternalSecret`/`SecretStore` CRD-based standard for this problem, and the `onepasswordSDK` provider
talks to 1Password directly via a service-account token — no Connect server to run at all.

### Installation

Create a 1Password service account, scoped to read-only access on the `Kubernetes` vault (a service
account can never be granted the built-in Personal/Private/Employee vaults or the default Shared
vault, so a named vault like `Kubernetes` is required):

```bash
op service-account create k8s-eso --vault Kubernetes:read_items
```

Seal the resulting token the same way every other bootstrap secret in this repo is sealed (see
[Migrating a bootstrap secret to External Secrets Operator](#migrating-a-bootstrap-secret-to-external-secrets-operator)
for why this one specifically has to exist before ESO can sync anything else):

```bash
kubectl create secret generic onepassword-sa-token \
  --from-literal=token='<service-account-token>' \
  --namespace external-secrets --dry-run=client -o yaml > raw-sa-token.yaml
kubeseal -o yaml < raw-sa-token.yaml > sealedsecret-onepassword-sa-token.yaml
rm raw-sa-token.yaml
```

The ciphertext is bound to the `sealed-secrets` controller's current key pair. Back that key up
somewhere outside the cluster (1Password works) — a rebuilt cluster gets a new pair and can't decrypt
this file otherwise; see [Bootstrap sequence summary](#bootstrap-sequence-summary):

```bash
kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key=active -o yaml > sealed-secrets-key.yaml
```

One cluster-wide `ClusterSecretStore` (`addons/external-secrets/clustersecretstore-onepassword.yaml`)
wires that token to the `Kubernetes` vault — every `ExternalSecret` in this cluster references it by
name, regardless of namespace:

```yaml
apiVersion: external-secrets.io/v1
kind: ClusterSecretStore
metadata:
  name: onepassword
spec:
  provider:
    onepasswordSDK:
      vault: Kubernetes
      auth:
        serviceAccountSecretRef:
          name: onepassword-sa-token
          key: token
          namespace: external-secrets
      cache:
        ttl: 5m
        maxSize: 100
```

Pod restarts on secret rotation (the old Operator's `autoRestart`) are covered by a separate addon,
[stakater/reloader](https://github.com/stakater/Reloader) — annotate a Deployment with
`reloader.stakater.com/auto: "true"` and it restarts automatically when a Secret/ConfigMap it
references changes. Every workload consuming an ESO-managed Secret via an env var or non-Kargo/-Grafana
credential should carry this annotation; `cloudflared`, `external-dns`, and `kube-prometheus-stack`'s
Grafana are the current examples.

### How to use

Create an `ExternalSecret` to fetch a whole 1Password item's fields into a Secret. `remoteRef.key`
(or `extract.key`) is the item's **title**, not a full `vaults/.../items/...` path — the vault is
already fixed on the `ClusterSecretStore` above:

```yaml
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: SECRET_NAME
spec:
  refreshInterval: 24h
  secretStoreRef:
    kind: ClusterSecretStore
    name: onepassword
  target:
    name: SECRET_NAME
    creationPolicy: Owner
  dataFrom:
    - extract:
        key: ITEM_TITLE
```

Every field **label** on the item becomes a Secret data key, verbatim — same generic mechanism the
old Operator used. To pull a single field instead of the whole item (useful when the item carries
built-in fields beyond the one you need — see the gotcha below), add `property: FIELD_LABEL` under
`extract`, or use `data:`/`remoteRef` instead of `dataFrom:`/`extract` for an explicit per-key list.
To add labels or a Secret `type` without touching what's fetched, use `target.template.metadata` (see
`argocd-repo-auth.yaml`'s `argocd.argoproj.io/secret-type: repository` label in `charts/tenant`) — and
if you also need `target.template.data`, set `mergePolicy: Merge` or every fetched field not
explicitly re-listed there gets silently dropped.

There is no annotation-based auto-inject equivalent to the old Operator's
`operator.1password.io/item-path`/`item-name` Deployment annotations — every consumer gets an
explicit `ExternalSecret` resource instead, which is more verbose but fully reviewable in a diff
(the same tradeoff this repo already made for Helm values vs `--set`, see
[Architecture](#architecture)).

### Refresh interval and the 1Password rate limit

Use `refreshInterval: 24h`. 1Password allows this account 1,000 service-account requests per 24 hours, for
all tokens together ([rate limits](https://www.1password.dev/service-accounts/rate-limits/)). At `1h`, 26
ExternalSecrets made about 47 calls per hour, close to that limit. On 2027-01-01 it ran out soon after a full
cluster restart, when ESO fetches everything again, and 14 ExternalSecrets failed with `rate limit exceeded`.

- Existing Secrets keep their last synced values, so running workloads are not affected.
- It clears by itself when the limit resets. Don't restart ESO: that only makes it fetch everything again.
- Check the usage and the reset time with `op service-account ratelimit k8s-eso`.
- A changed 1Password item can take up to a day to sync. To apply it now:
  `kubectl -n <ns> annotate externalsecret <name> force-sync=$(date +%s) --overwrite`.

### Known gotcha: URLs, Notes, and Sections aren't extracted

The `onepasswordSDK` provider's `extract`/`property` only reads an item's custom `Fields[]`. It
silently ignores 1Password's built-in structural blocks — the item's URLs/website widget, its Notes
section, and any field living inside a named Section — even though the old Connect-based Operator
surfaced some of these (flattened under whatever label they had, e.g. a URL field labeled `website`
or a renamed label like `url`). There is no error: the field is just absent from the generated
Secret, same shape as a field that was never created.

This broke ArgoCD's own repo credential for real on 2026-08-29, mid-migration: the `homelab-gh-pat-argocd-homelab`
item had its `url` value stored in the built-in website widget (renamed from the default `website`
label), so `extract` produced a Secret with `type`/`username`/`password` but no `url` — and ArgoCD
indexes repo credentials by `url`, so it lost the ability to read this repository entirely until the
field was recreated as a genuine custom `text` field. It also (harmlessly, since nothing reads them)
dropped `kargo-admin`'s and `grafana-admin-password`'s built-in `website` field, and
`kargo-image-auth`'s built-in Notes field.

**When creating or auditing any 1Password item an `ExternalSecret` reads:** every field the Secret
needs must be a genuine custom `text`/`password` field, never the item's built-in website/Notes/Section
UI widgets, even if 1Password lets you rename that widget's label to look like a normal field.

### Creating a docker-registry (imagePullSecret) item

ESO has no docker-registry-specific logic: `extract` copies 1Password item field **labels** straight
into the generated Secret's `data` keys, verbatim — the same generic mechanism as [How to
use](#how-to-use) above. To get a working `kubernetes.io/dockerconfigjson` image pull secret out of
it, two things have to line up:

1. The `ExternalSecret` needs `target.template.type: kubernetes.io/dockerconfigjson` (with
   `mergePolicy: Merge` if `template.data` is also set, so the extracted fields still pass through).
2. Kubernetes requires that Secret type to carry exactly one data key, `.dockerconfigjson`,
   containing the full Docker config JSON. So the 1Password item itself needs a field **labeled
   exactly `.dockerconfigjson`** (the leading dot is a valid Secret data-key character, so it's
   preserved as-is) whose value is that JSON blob — not the individual username/password. See
   `charts/tenant/templates/kargo-image-auth.yaml` / the `kargo-image-auth` `ExternalSecret` for a
   real example already using this pattern (extracting the whole item, `.dockerconfigjson` field
   included).

Each app has its own classic PAT (`read:packages`) and its own 1Password item, named
`homelab-gh-pat-registry-ghcr-<app>` (the `onepassword.imageItem` in `apps/<app>/config.json`), so
renewing one app's token never touches another's. Generate that JSON blob with `kubectl`
(`--dry-run=client` never touches the cluster) and the PAT pulled straight from the same 1Password
item, then paste the output into the `.dockerconfigjson` field on that item:

```bash
ITEM=homelab-gh-pat-registry-ghcr-<app>
kubectl create secret docker-registry ghcr-pull \
  --docker-server=ghcr.io \
  --docker-username=$(op item get "$ITEM" --fields username) \
  --docker-password=$(op item get "$ITEM" --fields password --reveal) \
  --dry-run=client -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d
```

After renewing a PAT, ESO only picks it up on the next `refreshInterval` (24h). To apply it now,
force-sync the app's ExternalSecrets (`kargo-image-auth` in `<app>`, `ghcr-pull` in `<app>-dev`/
`<app>-prd`) with `kubectl annotate externalsecret -n <ns> <name> force-sync=$(date +%s)
--overwrite`, then make the Warehouse retry with `kubectl annotate warehouse -n <app> <app>
kargo.akuity.io/refresh=$(date +%s) --overwrite` (after failures it backs off for several minutes).

Kustomize/ArgoCD only ever render the `ExternalSecret` pointer above — it carries no secret material.
The real Secret is materialized afterward, in-cluster, when ESO reconciles that resource against
1Password directly; there's no way for Kustomize itself to build a docker-registry Secret from a
1Password item (it has no 1Password awareness, and its generators only read literals/files already
present in the repo at render time).

### Migrating a bootstrap secret to External Secrets Operator

Worked example: the ArgoCD repo credential (`argocd/repo-gh-dyegoe-homelab`, see
[Bootstrap ArgoCD](#bootstrap-from-zero), including the 1Password item it's sourced from) started as a
plain imperative Secret, since it has to exist before ArgoCD — and therefore before ESO — can sync
anything. Once ESO is up, it can take over managing that Secret:

1. Add the `ExternalSecret` manifest (`argocd/install/externalsecret-github-dyegoe-homelab.yaml`),
   pointing at the same 1Password item created during bootstrap:

   ```yaml
   apiVersion: external-secrets.io/v1
   kind: ExternalSecret
   metadata:
     name: repo-gh-dyegoe-homelab
     namespace: argocd
   spec:
     refreshInterval: 24h
     secretStoreRef:
       kind: ClusterSecretStore
       name: onepassword
     target:
       name: repo-gh-dyegoe-homelab
       creationPolicy: Owner
       template:
         metadata:
           labels:
             argocd.argoproj.io/secret-type: repository
     dataFrom:
       - extract:
           key: homelab-gh-pat-argocd-homelab
   ```

2. Wire it into `argocd/install/kustomization.yaml`'s `resources`.

3. Commit and push. Once ArgoCD syncs, it prunes the previous resource pointing at this Secret
   (whatever mechanism owned it before — a `OnePasswordItem` CR, or nothing at all for a truly
   imperative bootstrap Secret). **If the Secret already exists and is owned by something else**
   (an `ownerReference` to a CR, or no owner at all), ESO's `creationPolicy: Owner` won't adopt it —
   delete it by hand once the `ExternalSecret` is `Ready`, and ESO recreates it under its own
   ownership:

   ```bash
   kubectl -n argocd delete secret repo-gh-dyegoe-homelab
   ```

   Note this can also happen automatically and by surprise: if the Secret's _previous_ owner was a
   CR that ArgoCD prunes in the same sync as this change (as happened here — the old
   `OnePasswordItem`), Kubernetes garbage-collects the Secret the instant the CR is pruned, before
   ESO gets a chance to react. ESO recreates it right away, but until it does there's a real gap
   where the credential doesn't exist — for a credential ArgoCD itself depends on to sync (like this
   one), that gap can look like a full repo-access outage. Watch `argocd repo list` after this kind
   of change, not just the `ExternalSecret`'s own `Ready` condition.

4. Verify:

   ```bash
   argocd repo get --refresh hard https://github.com/dyegoe/homelab.git
   ```

From this point on, rotating the PAT is just updating the `password` field on the 1Password item — see
[Rotating the ArgoCD repo credential](#rotating-the-argocd-repo-credential).

### Known issue: SDK WASM instance wedges after a network error (recheck when onepassword-sdk-go moves past v0.5.0)

**Status: open, mitigated by alerting.** Tracked in [#95](https://github.com/dyegoe/homelab/issues/95). On 2026-09-08 every `ExternalSecret` in the cluster went
`Ready=False` at once and stayed that way for ~30 hours, with every ArgoCD `Application` that owns
one showing `Degraded`. The `ClusterSecretStore` stayed `Valid` the whole time and nothing in
1Password had changed. Every reconcile failed with:

```text
error processing spec.dataFrom[0].extract, err: failed to list items: failed to list items:
wasm error: out of bounds memory access
wasm stack trace:
        op_extism_core.wasm._ZN8dlmalloc8dlmalloc17Dlmalloc$LT$A$GT$6malloc17h44b8dc71ab434912E(i32) i32
        op_extism_core.wasm._ZN10extism_pdk6extism10load_input17h1fed4249c383a9e7E(i32)
        op_extism_core.wasm.invoke() i32
```

**Root cause**, from the controller's logs in Loki: between 05:15:29 and 05:15:53 UTC CoreDNS
returned `SERVFAIL` for `my.1password.com` (a sub-minute resolver blip, visible in CoreDNS's own logs
for other external names too), and all 20 `ExternalSecret`s happened to refresh inside that window.
Each failed lookup surfaced inside the
[1Password Go SDK](https://github.com/1Password/onepassword-sdk-go) (`v0.4.1`, pinned by ESO
`v2.10.0`'s `providers/v1/onepasswordsdk/go.mod`) as a Go panic in its `extism`/`wazero` WASM host
call, "recovered by wazero". The very next call, 40 ms after the last of those, failed with
`out of bounds memory access` at memory allocation, and every SDK call since failed the same way —
the recovered panics evidently left the WASM instance's heap corrupted. ESO's
`onepasswordsdk` provider caches the SDK client, keyed on the `ClusterSecretStore`'s
`resourceVersion`, and never recreates it on error, so the wedged instance was reused until the pod
was restarted. The controller also has no liveness probe and no memory limit, so nothing self-healed;
its working set climbed from a flat ~207 MiB to 440 MiB over the following day while stuck in the
error loop.

**Fix** (mutating — run it yourself): restart the controller, which creates a fresh SDK client and
WASM instance. Every `ExternalSecret` went `Ready` after the restart on 2026-09-09:

```bash
kubectl -n external-secrets rollout restart deploy/external-secrets
kubectl get externalsecrets -A
```

Bumping the `ClusterSecretStore`'s `resourceVersion` (any annotation change) also forces a new
cached client, but leaves the broken one and its memory behind — the restart is cleaner.

**Alerting** so this can never sit unnoticed for 30 hours again:
`addons/external-secrets/prometheusrule-external-secrets.yaml` fires `ExternalSecretNotReady`
(warning, per object, 15m) and `ExternalSecretsMostlyNotReady` (critical, half or more of all
`ExternalSecret`s, 10m — the store/controller-level signature of this bug) to Telegram via the
default route. Note the metric's namespace label for the `ExternalSecret` itself is
`exported_namespace`; `namespace` is the scrape target's (`external-secrets`).

**Upstream**: both filed 2026-09-09 —
[1Password/onepassword-sdk-go#288](https://github.com/1Password/onepassword-sdk-go/issues/288) (the
root cause: a recovered host-function panic leaves the WASM instance unusable) and
[external-secrets/external-secrets#6941](https://github.com/external-secrets/external-secrets/issues/6941)
(the provider never drops a cached client after an unrecoverable WASM error). Either fix alone would
have bounded this to one failed reconcile.

**Recheck when**: an ESO release bumps `github.com/1password/onepassword-sdk-go` past `v0.5.0` in
`providers/v1/onepasswordsdk/go.mod` (Renovate's ESO PR is the trigger — check that file at the new
tag), or the provider's client-caching behaviour changes. Rechecked on ESO `v3.0.0` (`v0.5.0`,
[#309](https://github.com/dyegoe/homelab/pull/309)): both upstream issues remain open (`v0.5.0` only
deduplicated concurrent WASM core initialisation, not the host-function panic, and ESO's client
cache is unchanged). Until then, `ExternalSecretsMostlyNotReady` plus the restart above is the
runbook.

## Observability

Metrics and logs for the cluster, replacing an earlier split Prometheus/Grafana/Loki/Alloy-operator setup
from a previous iteration of this homelab.

### Architecture

Four addons:

- `prometheus-operator-crds` (sync-wave `-8`) — just the Prometheus Operator CRDs (`ServiceMonitor`,
  `PodMonitor`, `PrometheusRule`, ...), split out from the main chart and sync'd early so every other
  addon's `ServiceMonitor` can render regardless of how early it syncs. `kube-prometheus-stack` itself
  can't sync that early — its Prometheus/Grafana persistence needs Longhorn, which lands much later — so
  without this split there'd be a chicken-and-egg deadlock between Cilium's `ServiceMonitor` (wave `-7`)
  and the CRD that defines it.
- `kube-prometheus-stack` (sync-wave `-1`, after `longhorn`) — Prometheus, Grafana, Alertmanager,
  kube-state-metrics, node-exporter.
- `loki` (sync-wave `-1`) — log storage, SingleBinary mode on a Longhorn-backed PVC.
- `alloy` (sync-wave `0`, DaemonSet) — log shipping only, not metrics: tails every pod's logs via
  `loki.source.kubernetes`, and receives Talos's own kernel/service logs over TCP
  (`otelcol.receiver.tcplog`) via a dedicated LoadBalancer Service.

Resource requests/limits, Grafana's `Recreate` deployment strategy, and Loki's PVC auto-delete guard in
`addons/kube-prometheus-stack/helm/values.yaml` and `addons/loki/helm/values.yaml` are carried over from
concrete incidents on this same hardware in the previous iteration of this stack (unbounded resources
exhausting the 3-node cluster, Grafana stuck on redeploy behind a single RWO PVC, Loki losing history on
StatefulSet recreation) — see the comments in those files for specifics.

### Accessing Grafana

`https://grafana.nodes.ee`. Credentials come from the `homelab-grafana` 1Password item, materialized by
`addons/kube-prometheus-stack/externalsecret-grafana-admin-password.yaml` (an `ExternalSecret` —
see [External Secrets Operator](#external-secrets-operator)) into the `grafana-admin-password` Secret,
which `grafana.admin.existingSecret`/`userKey: username`/`passwordKey: password` in
`addons/kube-prometheus-stack/helm/values.yaml` point at. Note the Secret key is `password`, not the
1Password item's `confirmNew` field label — the SDK provider surfaces this item's built-in password
field under the key `password` regardless of what custom label the field itself carries in 1Password.

### Viewing logs

Logs live in Loki, browsed from Grafana's **Explore** tab (compass icon) with the **Loki** datasource
selected. There's no bundled log dashboard — Explore is the primary way to browse logs today.

Pod logs (every namespace, tailed by Alloy via the Kubernetes API — no `hostPath` mount needed):

```logql
{namespace="cert-manager"}
{namespace="monitoring", pod="grafana-864965887b-pkrdl", container="grafana"}
{namespace="cert-manager"} |= "error"
```

Available labels: `namespace`, `pod`, `container`, `node`, `job`, `service_name`.

Talos's own logs (kernel + service, from all 3 nodes, shipped via `machine.logging.destinations` +
`KmsgLogConfig` in `talos/patches/node.yaml`):

```logql
{job="talos"}
{job="talos"} | json | talos_service="machined"
{job="talos"} | json | facility="kern"
```

The log line itself is the raw `json_lines` text Talos sends — it isn't parsed at ingest (standard Loki
practice: index less, parse at query time), so use LogQL's `| json` pipeline stage to pull out fields.
Service logs carry `talos-service`/`talos-level`/`msg`/`talos-time`; kernel logs carry
`facility`/`priority`/`msg`/`clock` instead — no `talos-service` field, since they don't come from a
Talos service.

### Alerting (Telegram)

Alertmanager routes to a `telegram` receiver by default (`addons/kube-prometheus-stack/helm/values.yaml`'s
`alertmanager.config`), ported from the old homelab-gitops repo's setup. The bot token/chat ID come from
the existing `homelab-telegram-bot-token` 1Password item (API Credential type: `credential` field is the
bot token, `chat_id` is the target chat) via `addons/kube-prometheus-stack/externalsecret-telegram-bot-token.yaml`
(an `ExternalSecret` extracting the whole item — see [External Secrets Operator](#external-secrets-operator))
— injected as a Secret mounted into the Alertmanager pod at `/etc/alertmanager/secrets/telegram-bot-token/`.
Alertmanager's StatefulSet-owned pod isn't covered by the Reloader annotation pattern used for
Grafana/cloudflared/external-dns, but since the Secret is file-mounted (not an env var), the kubelet
propagates a rotated value into the running pod on its own — no restart needed either way.
kube-prometheus-stack's own default `inhibit_rules`/`templates` are left untouched (only `route`/
`receivers` are overridden), so Helm's map merge keeps the chart's severity-based inhibition.

`Watchdog` — kube-prometheus-stack's bundled always-firing heartbeat alert (`vector(1)`, confirmed live
via `ALERTS{alertname="Watchdog"}`) — is explicitly routed to the built-in `null` receiver so it doesn't
spam Telegram every `repeat_interval`. Everything else routes to `telegram`, grouped by
`alertname`/`namespace`/`job`.

To verify the pipeline end-to-end without waiting for a real alert, temporarily route `Watchdog` to
`telegram` instead of `null` in the config above and sync — a message should arrive within a few minutes
(`group_wait: 30s`) — then revert.

**Custom alert rules** live next to the addon they watch, as a `PrometheusRule` in
`addons/<name>/prometheusrule-<name>.yaml` (added to that addon's `kustomization.yaml`), not in
`kube-prometheus-stack`'s values. Prometheus picks them up from any namespace and without a
`release:` label because `ruleSelectorNilUsesHelmValues: false` is set — the same reason every
addon's unlabeled `ServiceMonitor` works. The first one is
`addons/external-secrets/prometheusrule-external-secrets.yaml` (see
[Known issue: SDK WASM instance wedges after a network error](#known-issue-sdk-wasm-instance-wedges-after-a-network-error-recheck-when-onepassword-sdk-go-moves-past-v050)
for what it guards against). The Alertmanager route above doesn't match on `severity`: everything
not explicitly sent to `null` reaches Telegram, so `severity` is informational.

### Metrics dashboards

Grafana comes with kube-prometheus-stack's bundled dashboards (Kubernetes cluster/node/pod views,
CoreDNS, etcd, etc.) under **Dashboards**. One known gap, not a bug to chase if rediscovered:

- The Alertmanager Grafana datasource plugin ships with `autoEnabled: false`, so it 500s with
  `plugin.unavailable` when viewed through Grafana. Alertmanager's own UI works fine standalone
  ([#98](https://github.com/dyegoe/homelab/issues/98), not planned).

**The `cluster` label**: the bundled "kubernetes-mixin" dashboards (Compute Resources: Namespace/Pod/
Workload, …) key off a hidden `$cluster` variable sourced from a `cluster` label on scraped series.
`externalLabels` doesn't provide it, because it only labels data leaving Prometheus (alerts,
federation, remote-write). A default Prometheus Operator **scrape class**
(`prometheus.prometheusSpec.scrapeClasses`, `default: true`) relabels `cluster: k8s.nodes.ee` onto
every ServiceMonitor/PodMonitor target in one place, so no addon's monitor needs editing. Two
exceptions set the same value themselves: the raw `kube-etcd` scrape job (scrape classes don't apply
to `additionalScrapeConfigs`), and Loki's chart, whose ServiceMonitor would otherwise relabel
`cluster` to its release name (`clusterLabelOverride` in `addons/loki/helm/values.yaml`)
([#97](https://github.com/dyegoe/homelab/issues/97)).

**etcd** is a native Talos host service, not a Kubernetes workload, so there's no pod for the chart's
default `component: etcd` selector to match. `talos/patches/etcd-metrics.yaml` opens a
plain-HTTP metrics listener on each node (`listen-metrics-urls: http://0.0.0.0:2381`; Talos v1.14 otherwise
serves metrics only on port 2383 behind etcd client mTLS). Applying it needs a reboot per node: Talos
doesn't restart etcd on a spec change and refuses `talosctl service etcd restart`. Prometheus scrapes the
three nodes through a static `kube-etcd` job in `prometheus.prometheusSpec.additionalScrapeConfigs`, not
through the chart's `kubeEtcd.endpoints`. That option renders a v1 `Endpoints` object, which ArgoCD's default
`resource.exclusions` silently drops, leaving the Service with no targets. `kubeEtcd.enabled` stays on
(with its Service/ServiceMonitor off) because it also turns on the chart's bundled etcd dashboard and alert
rules. Keep the scrape targets in sync with the machines in `talos/cluster.yaml` when nodes change
([#96](https://github.com/dyegoe/homelab/issues/96)).

Every addon with a live Prometheus target also ships its own dashboard(s), as a `ConfigMap` labeled
`grafana_dashboard: "1"` in `addons/<name>/dashboards/` (auto-discovered by Grafana's sidecar, which has
`searchNamespace: ALL`) — see each addon's `kustomization.yaml` for the list and provenance (ported from
upstream vs. hand-built). Loki's and Alloy's are hand-built rather than ported verbatim from their
official upstream mixins (`grafana/loki`'s `loki-mixin`, `grafana/alloy`'s `alloy-mixin`):

- Loki's mixin dashboards (reads/writes/chunks/etc.) are written for a microservices-split deployment
  (per-component jobs like `loki-ingester`/`loki-querier`) and key panels off recording rules
  (`cluster_job_route:*:sum_rate`) this cluster doesn't deploy — irrelevant here since Loki runs as
  `deploymentMode: SingleBinary`. `addons/loki/dashboards/loki.json` covers the same operational signals
  (request rate/latency, ingestion, discards, chunk flush, query latency) with plain PromQL instead.
- Alloy's mixin dashboards were kept close to upstream (`addons/alloy/dashboards/*.json`) but had their
  multi-cluster `cluster`/`namespace`/`job` template variables collapsed to a single `pod` selector,
  since this Prometheus never sets a `cluster` label on Alloy's series — same underlying gap as the
  kubernetes-mixin one above, just resolved per-dashboard here instead of left as a gap.
- Kargo has no official Grafana dashboard/mixin. The controller in chart `1.12.5` also exposes
  `kargo_stages_by_ready_reason`, a gauge counting Stages by project and Ready-condition reason
  (control-flow Stages are omitted). The `addons/kargo/dashboards/kargo-controllers.json` dashboard
  includes it alongside the generic controller-runtime/workqueue/Go-runtime signals; those
  reconcile metrics' `controller` label maps to actual Kargo resource types
  (`promotion`/`stage`/`warehouse`/`control_flow_stage`/`project`/...). The readiness gauge is useful
  business-level signal, but Kargo still exposes no promotion counts or verification history/
  outcomes. The `api` and `garbageCollector` components have no metrics support in the chart.

Every panel's PromQL was checked against live Prometheus metric names before writing, not assumed.

### Known log noise (resolved in Kubernetes v1.37)

**Status: resolved.** Rechecked 2026-09-09 on Kubernetes `v1.37.0` / Talos `v1.14.0`: a 7-day Loki
query for `{namespace="kube-system", container="kube-apiserver"} |= "createTransport"` returns
nothing. Kept as the record of how the issue was tracked.

Between 2026-08-16 and the `v1.37.0` upgrade, `{namespace="kube-system"} |= "2379"` showed recurring
`kube-apiserver` warnings on all 3 nodes, every ~10-30s, e.g.:

```text
W0816 19:53:07.904157       1 logging.go:55] [core] [Channel #32593 SubChannel #32594] grpc:
addrConn.createTransport failed to connect to {Addr: "127.0.0.1:2379", ServerName: "127.0.0.1:2379", }.
Err: connection error: desc = "transport: authentication handshake failed: context canceled"
```

Root cause, confirmed upstream in [kubernetes/kubernetes#134080](https://github.com/kubernetes/kubernetes/issues/134080):
`kube-apiserver` was recreating its etcd client on every metrics scrape instead of reusing a cached
connection — harmless log churn, not an actual etcd/apiserver problem (cluster health was unaffected).
Fixed by [kubernetes/kubernetes#138075](https://github.com/kubernetes/kubernetes/pull/138075), merged
2026-04-22, targeting Kubernetes v1.37. This cluster was on `v1.36.2` when the entry was opened,
with an explicit recheck trigger (bump `kubernetesVersion` in `talos/topf.yaml` past `1.36.2`); the
trigger fired with the upgrade to `v1.37.0` and the recheck confirmed the fix.

## Storage (Longhorn)

### Backups (Cloudflare R2)

Two replicas cover a node or disk loss, not the loss of the cluster. Backups go off-cluster to a
Cloudflare R2 bucket (`longhorn-backup`, S3-compatible), tracked in
[#129](https://github.com/dyegoe/homelab/issues/129). The bucket was created by hand in the
Cloudflare dashboard, with an R2 API token scoped to **Object Read & Write on that bucket only**.

**Why R2 and why opt-in.** R2 Standard storage is $0.015/GB-month with 10 GB-month, 1M Class A and
10M Class B operations free and no egress fees ([pricing](https://developers.cloudflare.com/r2/pricing/),
checked 2026-10-20; the free tier does not apply to Infrequent Access, so don't use that class). The
small volumes fit in the free tier. Prometheus (~50 GB) and Loki (~9 GB) are re-creatable telemetry
and would be nearly all the billable bytes (~$0.60-0.75/month), so they are **not** backed up.
CloudNativePG volumes aren't opted in either: Postgres is backed up by the database itself, with
point-in-time recovery. See [Postgres backups](#postgres-backups-cloudnativepg--r2).

| Piece                                                                                                                                               | File                                                                                               |
| --------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------- |
| Credentials (ExternalSecret from 1Password item `homelab-longhorn-r2-backup`, fields `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_ENDPOINTS`) | [`externalsecret-longhorn-r2-backup.yaml`](addons/longhorn/externalsecret-longhorn-r2-backup.yaml) |
| Backup target `s3://longhorn-backup@auto/`                                                                                                          | `defaultBackupStore` in [`helm/values.yaml`](addons/longhorn/helm/values.yaml)                     |
| Daily backup at 02:00 UTC, retain 7, group `backup`                                                                                                 | [`recurringjob-backup-daily.yaml`](addons/longhorn/recurringjob-backup-daily.yaml)                 |
| `longhorn-backup` StorageClass (not default; puts its volumes in the `backup` group)                                                                | [`storageclass-longhorn-backup.yaml`](addons/longhorn/storageclass-longhorn-backup.yaml)           |
| `LonghornBackupFailed` alert (Telegram)                                                                                                             | [`prometheusrule-longhorn-backup.yaml`](addons/longhorn/prometheusrule-longhorn-backup.yaml)       |

The alert only fires for a backup that ran and failed. A backup that never starts creates no
metric, so also check periodically:

```bash
kubectl -n longhorn-system get backuptargets.longhorn.io        # AVAILABLE should be true
kubectl -n longhorn-system get backups.longhorn.io              # one per run, STATE Completed
```

**Opting a volume in.** New PVCs: set `storageClassName: longhorn-backup`. An existing volume's
StorageClass can't change, so either label the Longhorn volume
(`kubectl -n longhorn-system label volumes.longhorn.io <pvc-name> recurring-job-group.longhorn.io/backup=enabled`)
or migrate by restore, below.

**Migrating an existing volume by restore** (mutating, run it yourself; example: Grafana's PVC,
`monitoring/grafana`). The old PV has `reclaimPolicy: Retain`, so nothing is deleted until you do it.

1. Label the old volume into the `backup` group and take the first backup (UI: Volume → Create
   Backup, or wait for 02:00 UTC). Wait for the backup to show `Completed` and
   `kubectl -n longhorn-system get backups.longhorn.io`.
2. Scale the workload to 0 so nothing writes between the backup and the cutover.
3. In the Longhorn UI: Backup → the volume → Restore Latest Backup. Give it a new name, keep the
   replica count at 2. This creates a new Longhorn volume holding the backed-up data.
4. Create a PV/PVC for the restored volume (UI: Volume → Create PV/PVC), with the PVC in the
   workload's namespace under the **same name** the workload expects, `storageClassName:
longhorn-backup`. The old PVC must be deleted first (its PV stays, being `Retain`).
5. Point the chart values at the new PVC if the name or class changed, scale the workload back up,
   and verify the data.
6. Once happy, delete the old PV and its Longhorn volume.

The same steps without 5-6 are the **restore drill**: restore the latest backup of any opted-in
volume into a throwaway volume, mount it with a scratch pod, check the data, delete both.

### Volume health alerts

[`prometheusrule-longhorn-volumes.yaml`](addons/longhorn/prometheusrule-longhorn-volumes.yaml)
(#244) sends two alerts to Telegram:

- `LonghornVolumeDegraded` (warning) fires when a volume has been degraded for **30 minutes**. Every
  node reboot degrades the volumes that had a replica on that node until the replica rebuilds. In
  the Talos upgrades that took up to ~9 minutes, so 30m only fires for a rebuild that's stuck or a
  node that stays down.
- `LonghornVolumeFaulted` (critical) fires when a volume has no healthy replica left.

Since Longhorn v1.11.0, `longhorn_volume_robustness` (and `longhorn_volume_state`) put the state in
a `state` label, one series per value, set to 1 on the current state and 0 on the others
([longhorn#10723](https://github.com/longhorn/longhorn/issues/10723)). Always filter on `state`,
e.g. `longhorn_volume_robustness{state="degraded"} == 1`. A plain `max(longhorn_volume_robustness)`
is always 1, which once made the metric look stuck on healthy during upgrades.

### Known issue (mitigated): removed system snapshot never purged, volume uses ~2x its size

**Status: closed 2026-11-28, mitigated by a nightly `snapshot-cleanup` RecurringJob (see Mitigation
below); the leftover snapshot is upstream design, only the stalled 09-04 prune is unexplained.** The
mitigation held through the 2026-11-27 Talos v1.14.7 upgrade's replica rebuilds: the next 03:00 run
completed, and the Prometheus volume's `actualSize` went from 53.5 GB back to 49.3 GB (~1x its
50 GiB). The leftover `markRemoved` snapshots are still there, as expected. Tracked in
[#93](https://github.com/dyegoe/homelab/issues/93), which also has the evidence from the **2026-10-12 recurrence** (every volume left with a
removed-but-unmerged base snapshot after the Talos upgrade's replica rebuilds). On 2026-09-30 the
Prometheus volume (`pvc-4d4454f9-99b0-409e-bd4f-43dd9158143b`, 50 GiB) showed an actual size of
94.8 GiB in the Longhorn UI. Nothing was wrong with the filesystem — `actualSize` is the physical
size of the replica's layers (snapshot files plus the live `volume-head`), not the logical size.

**Root cause of the bloat**: a system snapshot (`userCreated: false`, created 2026-09-04 14:20 during
a replica rebuild) was marked `removed: true` but never merged away. It held ~47 GiB of the volume as
it was on 09-04; Prometheus then rewrote most of its TSDB (WAL churn, compaction, block deletion) and
Longhorn wrote those changes into the head instead of overwriting the snapshot's blocks, so the head
grew to ~47 GiB as well. The instance-manager log shows the removal starting on 09-04 (`Pruning
overlapping chunks from volume-snap-…`) with no completion line, then the replica was recreated on
09-06 and both replicas were replaced by the v1.12.1 → v1.13.0 live engine upgrade on 09-30 — either
could have interrupted it. There was no error anywhere and the engine's `purgeStatus` was idle, and
`auto-cleanup-system-generated-snapshot` was already `true`, so _why_ nothing retried is not known.
At the time there were no `RecurringJob`s in the cluster, so nothing scheduled a retry either.

**The leftover snapshot itself is upstream design.** Deleting a snapshot means coalescing it into
its child, and the latest snapshot's only child is the live `volume-head`, so it cannot be deleted:
on the v1 data engine the Snapshot CR stays, marked Removed with `READYTOUSE=false`
([concepts §2.4.3](https://longhorn.io/docs/1.13.0/concepts/),
[Create a Snapshot](https://longhorn.io/docs/1.13.0/snapshots-and-backups/setup-a-snapshot/)). A
purge _prunes_ it instead — punches holes wherever the head has overwritten its data, without
deleting the file ([snapshot prune enhancement](https://github.com/longhorn/longhorn/blob/master/enhancements/20220317-snapshot-prune.md)).
Maintainers confirm both: "due to the design, this snapshot cannot be removed"
([longhorn#9690](https://github.com/longhorn/longhorn/issues/9690)), "expected behavior or a known
issue from day 1", reported there for the same symptom of high-churn volumes growing toward 2x
([longhorn#11855](https://github.com/longhorn/longhorn/issues/11855)).

So a prune only reclaims what has been overwritten _by the time it runs_: ~all of it by 09-30
(50.7 GB → 1.2 GB), ~5 GB after one day following the 10-12 rebuild (52.35 GB → 47.23 GB). Nothing
prunes again on its own, so the double-counting grows back at the workload's rewrite rate
(Prometheus: ~300 MB/h, 52.4 → 57.5 GB in the 24 h after the rebuild). **Observed here, not
documented upstream**: purging an already-pruned snapshot again reclaims the blocks overwritten
since the last prune (09-30 and 10-13 were both re-purges). The prune doc does not say either way,
and the mitigation below depends on it.

**Symptom to look for**: `actualSize` ≈ 2x `spec.size`, plus a snapshot with `markRemoved: true` and
`readyToUse: false`:

```bash
kubectl -n longhorn-system get volumes.longhorn.io -o custom-columns=N:.metadata.name,SIZE:.spec.size,ACTUAL:.status.actualSize
kubectl -n longhorn-system get snapshots.longhorn.io -o custom-columns=V:.status.volume,N:.metadata.name,SIZE:.status.size,REMOVED:.status.markRemoved,READY:.status.readyToUse
```

**Fix** (mutating — run it yourself). The UI has no purge button; call the manager's `snapshotPurge`
action through the frontend service. Check free disk on the replica nodes first, since a purge needs
some temporary headroom:

```bash
kubectl -n longhorn-system port-forward svc/longhorn-frontend 8080:80
# second terminal:
curl -s -X POST 'http://localhost:8080/v1/volumes/<pvc-name>?action=snapshotPurge'
# watch: isPurging -> true, then state "complete", progress 100
kubectl -n longhorn-system get engines.longhorn.io <pvc-name>-e-0 -o jsonpath='{.status.purgeStatus}'
```

Result on 2026-09-30: `actualSize` went from 101.77 GB to 52.31 GB (48.7 GiB) and the stuck snapshot
shrank from 50.7 GB to 1.2 GB. On 2026-10-13: 57.50 GB → 52.38 GB, snapshot 52.35 GB → 47.23 GB
(still present, `markRemoved: true` — expected, see above).

**Mitigation**: [`addons/longhorn/recurringjob-snapshot-cleanup.yaml`](addons/longhorn/recurringjob-snapshot-cleanup.yaml)
runs Longhorn's `snapshot-cleanup` task (purge removed and system snapshots) nightly at 03:00 UTC for the
`default` recurring-job group, which every volume is in
(`recurring-job-group.longhorn.io/default: enabled`). That turns the manual purge above into a
daily one, so the most a volume should over-count is about one day of rewrites. Check it ran:

```bash
kubectl -n longhorn-system get cronjobs,jobs | grep snapshot-cleanup
```

Known upstream caveat for this cluster's v1.13.0:
[longhorn#13976](https://github.com/longhorn/longhorn/issues/13976) (open; Longhorn's own e2e test
of `snapshot-cleanup` cleaning system snapshots during a replica rebuild fails on v1.13.x, backport
to v1.13.1 tracked in [longhorn#13983](https://github.com/longhorn/longhorn/issues/13983)). The
related "one rebuilding replica aborts the whole run" bug,
[longhorn#13623](https://github.com/longhorn/longhorn/issues/13623), is already fixed in v1.13.0. So
the run most likely to fail is exactly the one after a rebuild, when the stuck snapshot appears.

**Recheck when**:

- the morning after any replica rebuild/engine upgrade: rerun the two detection commands and check
  the job pod didn't fail (`kubectl -n longhorn-system get jobs | grep snapshot-cleanup`); a
  failure there is likely #13976, and the manual purge above is the fallback;
- the Longhorn chart reaches v1.13.1 (Renovate PR): check #13983 shipped, then the above;
- if `actualSize` is still well over 1x after a _successful_ nightly run, re-purging doesn't
  re-prune after all: capture the engine's `status.purgeStatus` and the instance-manager log around
  the job, then file it upstream at [longhorn/longhorn](https://github.com/longhorn/longhorn/issues)
  and record the link here.

## Postgres backups (CloudNativePG → R2)

Apps that run their own CloudNativePG `Cluster` back it up with the
[Barman Cloud Plugin](https://github.com/cloudnative-pg/plugin-barman-cloud) (addon
`plugin-barman-cloud`, in `cnpg-system`). It takes base backups and archives WAL continuously, so
recovery can go to any point in time, not just the last backup. Recovery always builds a **new**
`Cluster` from the bucket. catering-calculator prd is the first and only user so far, tracked in
[#134](https://github.com/dyegoe/homelab/issues/134). Dev databases are rebuildable and aren't
backed up.

**Why not Longhorn backups.** A Longhorn backup of a Postgres volume is crash-consistent only, has no
point-in-time recovery, and would back up the standby's identical copy too. So CNPG volumes stay on
the default StorageClass, outside the Longhorn `backup` group.

### How it's wired

The backup objects live in the **app's repo**, in its prd overlay, because the `Cluster` they
attach to is app state. This repo provides the plugin, the AppProject permissions and the alerts.

| Piece                                                                                           | Where                                                                                                                                                |
| ----------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------- |
| Plugin (chart `plugin-barman-cloud`, needs cert-manager and CNPG ≥ 1.30)                        | [`argocd/addons/plugin-barman-cloud.yaml`](argocd/addons/plugin-barman-cloud.yaml)                                                                   |
| `apps` AppProject allows `ObjectStore`, `ScheduledBackup`, `PodMonitor`                         | [`argocd/install/appproject-apps.yaml`](argocd/install/appproject-apps.yaml)                                                                         |
| R2 bucket `catering-calculator-pg-backup`, token scoped to it (Object Read & Write)             | Cloudflare dashboard, by hand. 1Password item `homelab-catering-calculator-r2-backup`. Renewal: [#256](https://github.com/dyegoe/homelab/issues/256) |
| ExternalSecret, `ObjectStore` (gzip, `retentionPolicy: 30d`), daily `ScheduledBackup` 03:00 UTC | app repo `deploy/overlays/prd/`                                                                                                                      |
| `spec.plugins` with `isWALArchiver: true` on the `Cluster`                                      | app repo `deploy/overlays/prd/postgres-cluster-patch.yaml`                                                                                           |
| `PodMonitor` (port `metrics`); without it none of the alerts below can fire                     | app repo `deploy/overlays/prd/podmonitor.yaml`                                                                                                       |
| Alerts (Telegram)                                                                               | [`addons/cloudnative-pg/prometheusrule-cnpg-backup.yaml`](addons/cloudnative-pg/prometheusrule-cnpg-backup.yaml)                                     |

The bucket layout is `s3://<bucket>/<cluster name>/{base,wals}/`. The folder name is the source
`Cluster`'s name, which is what `serverName` refers to at recovery time.

**Alerts:**

- `CNPGWALArchivingFailing`: the primary's last failed archive is newer than its last success (15m).
- `CNPGWALArchiveBacklog`: more than 10 WAL files are waiting to be archived (30m).
- `CNPGBackupFailed`: the last failed base backup is newer than the last successful one.
- `CNPGBackupTooOld`: no successful base backup for 26h. This also catches a backup that never starts.

The backup alerts use the plugin's `barman_cloud_cloudnative_pg_io_*` metrics. The in-core
`cnpg_collector_*backup*` metrics are deprecated and stay `0` with `method: plugin`
([plugin docs](https://github.com/cloudnative-pg/plugin-barman-cloud/blob/v0.16.0/web/docs/observability.md)).
There's deliberately no "nothing archived for N hours" alert: `archive_timeout` only switches WAL
segments when something was written, so an idle database archives nothing for hours.

Checking by hand (`kubectl get backup` resolves to Longhorn's CRD, so use the full name):

```bash
kubectl -n catering-calculator-prd get backups.postgresql.cnpg.io
kubectl -n catering-calculator-prd get clusters.postgresql.cnpg.io catering-calculator \
  -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.message}{"\n"}{end}'   # ContinuousArchiving, LastBackupSucceeded
```

### Enabling backups on an existing Cluster: gotchas

Found while turning this on for catering-calculator prd on 2026-11-29:

1. **The old primary gets stuck at shutdown.** Adding `spec.plugins` to a running Cluster rolls the
   pods to inject the sidecar. With the default `primaryUpdateMethod: restart`, the old primary
   restarts in place. While it shuts down it already runs the plugin's `archive_command`, but it has
   no sidecar, so it can't archive its last WAL (`wal archive plugin is not available`). It then
   blocks its own shutdown for up to `stopDelay` (1800s by default). prd had about 3.5 minutes with
   no database. To avoid this, set `primaryUpdateMethod: switchover` first, so the already-updated
   standby gets promoted. If it does get stuck, `kubectl delete pod <old primary> --force
--grace-period=0` is safe: WAL that wasn't archived stays on the PVC, and the new pod uploads it.
2. **ESO's 1Password SDK provider takes `<item>/<field>` in `remoteRef.key`** for `data` entries.
   `property` only works with `dataFrom.extract`. Getting it wrong gives `secret reference has
invalid format - must be "op://<vault>/<item>/[section/]field"`.
3. **`immediate: true` on the ScheduledBackup races the sidecar.** It fires at sync time, before any
   instance has the sidecar, and fails with `requested plugin is not available`. Take the first
   base backup by hand once the rollout is done (manifest below).
4. **Merge order:** the homelab AppProject change has to be live before the app repo change syncs,
   or the `apps` project denies the whole prd sync.

On-demand base backup (mutating, run it yourself):

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: catering-calculator-manual-<date>
  namespace: catering-calculator-prd
spec:
  cluster:
    name: catering-calculator
  method: plugin
  pluginConfiguration:
    name: barman-cloud.cloudnative-pg.io
```

### Recovery runbook and drill

Recovery creates a new Cluster that bootstraps from the bucket. The same steps work as a drill into a
scratch namespace, or as a real restore into the app's namespace (stop the app first, and give the
new Cluster the name the app expects). Mutating, run it yourself.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: cnpg-restore-drill
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: catering-calculator-r2-backup
  namespace: cnpg-restore-drill
spec:
  refreshInterval: 24h
  secretStoreRef:
    kind: ClusterSecretStore
    name: onepassword
  target:
    name: catering-calculator-r2-backup
    creationPolicy: Owner
  data:
    - secretKey: AWS_ACCESS_KEY_ID
      remoteRef:
        key: homelab-catering-calculator-r2-backup/AWS_ACCESS_KEY_ID
    - secretKey: AWS_SECRET_ACCESS_KEY
      remoteRef:
        key: homelab-catering-calculator-r2-backup/AWS_SECRET_ACCESS_KEY
---
# The plugin reads the ObjectStore from the recovering Cluster's own namespace.
apiVersion: barmancloud.cnpg.io/v1
kind: ObjectStore
metadata:
  name: catering-calculator-r2
  namespace: cnpg-restore-drill
spec:
  configuration:
    destinationPath: s3://catering-calculator-pg-backup/
    endpointURL: https://<account-id>.r2.cloudflarestorage.com # AWS_ENDPOINTS in the 1Password item
    s3Credentials:
      accessKeyId:
        { name: catering-calculator-r2-backup, key: AWS_ACCESS_KEY_ID }
      secretAccessKey:
        { name: catering-calculator-r2-backup, key: AWS_SECRET_ACCESS_KEY }
    wal:
      compression: gzip
---
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: restore-drill
  namespace: cnpg-restore-drill
spec:
  instances: 1
  imageName: ghcr.io/cloudnative-pg/postgresql:18.4-system-trixie # same major version as the source
  storage:
    size: 2Gi
  bootstrap:
    recovery:
      source: origin
      # recoveryTarget:                      # point-in-time: a UTC time after the base backup ended
      #   targetTime: "2026-11-29T14:17:53Z"
  externalClusters:
    - name: origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters:
          barmanObjectName: catering-calculator-r2
          serverName: catering-calculator # the bucket folder = the source Cluster's name
  # No spec.plugins: a drill must never archive WAL into the source's bucket.
```

Then compare the data with the source, for example row counts per table with
`kubectl -n <ns> exec <pod> -c postgres -- psql -d catering -XAtc "select count(*) from ingredient"`.
CNPG deletes the `*-full-recovery` pod soon after recovery finishes, so follow its log while it runs
(`kubectl -n cnpg-restore-drill logs -f <pod> -c full-recovery`). The lines to look for are
`starting point-in-time recovery to ...`, `recovery stopping before commit of transaction ...`
(point-in-time only) and `archive recovery complete`. Clean up with
`kubectl delete namespace cnpg-restore-drill`. Deleting the Cluster also deletes its PVC, so to rerun
with a different target, delete the Cluster and apply again.

**Drill record (2026-11-29, prd base backup `20261129T132313`):**

- Full restore: done in about 30s, on new timeline 19 (source 18). Row counts matched prd exactly
  (3 dishes, 16 dish ingredients, 21 ingredients, migration version 4).
- Point-in-time: added an ingredient `pitr-drill` in prd at 14:18:10 UTC, then restored with
  `targetTime: 14:17:53Z`. The log said `recovery stopping before commit of transaction 820, time
2026-11-29 14:18:10`, and the restore had 21 ingredients and no `pitr-drill`, against 22 in prd.

## Remote herdr sessions

[herdr](https://github.com/herdrdev/herdr) is a terminal workspace manager for AI coding agents. The
`remote-herdr` addon ([`addons/remote-herdr/`](addons/remote-herdr/)) runs its server in a pod, so
sessions keep running while the laptop sleeps or changes networks, and the laptop reattaches over SSH.

- **Image**: `ghcr.io/dyegoe/remote-herdr`, built in a separate private repo: Debian slim with herdr,
  Claude Code and an `sshd` that runs as UID 1000.
- **Storage**: the whole home folder is one Longhorn volume in the `longhorn-backup` class, so it gets
  the [daily R2 backup](#backups-cloudflare-r2). It holds the Claude login, so the backups do too.
- **Access**: LoadBalancer IP `172.31.100.100`, port 2222, public key only. It has no Cloudflare Tunnel
  or public DNS name.
- **Isolation**: the agents run arbitrary commands, so the namespace enforces the `restricted` Pod
  Security level and the pod gets no Kubernetes credentials. There is no network policy: the pod can
  reach the rest of the network.

### Connecting

In `~/.ssh/config` on the laptop:

```text
Host remote-herdr
  HostName 172.31.100.100
  Port 2222
  User dyego
```

Then attach:

```bash
herdr --remote remote-herdr --remote-keybindings server
```

`--remote-keybindings server` uses the keybindings from the pod's own `~/.config/herdr/config.toml`
instead of the laptop's.

Away from home, connect through WireGuard on the Chateau first. The laptop's profile needs
`172.31.100.0/24` in `AllowedIPs`, and the router's firewall must allow that traffic.

### First-time setup

1. Create two items in the 1Password vault `Kubernetes`:

   | Item                                        | Field               | Value                                                                                                                      |
   | ------------------------------------------- | ------------------- | -------------------------------------------------------------------------------------------------------------------------- |
   | `homelab-gh-pat-registry-ghcr-remote-herdr` | `.dockerconfigjson` | GHCR pull token, see [Creating a docker-registry (imagePullSecret) item](#creating-a-docker-registry-imagepullsecret-item) |
   | `homelab-remote-herdr-ssh`                  | `authorized_keys`   | SSH **public** keys, one per line. Keep the private key in another vault: the cluster can read everything in this one      |

2. Sync the `remote-herdr` Application.
3. On the first SSH connection, check the host key against the pod's:

   ```bash
   kubectl -n remote-herdr exec remote-herdr-0 -- \
     ssh-keygen -lf /home/dyego/.config/sshd/ssh_host_ed25519_key.pub
   ```

4. Attach with herdr, start `claude` and log in. Work in one folder per project (e.g.
   `~/git/<project>`), not in the home folder: Claude Code doesn't remember the trust answer there.

### What survives a restart

| Survives                               | Lost                                                          |
| -------------------------------------- | ------------------------------------------------------------- |
| Everything in `/home/dyego`            | Programs running in a pane                                    |
| herdr workspaces and layout            | Layout changes from the last ~5 seconds, if the pod is killed |
| Claude conversations, resumed by herdr | Anything outside the home folder, e.g. packages               |
| The SSH host key                       |                                                               |

Tested 2026-12-31 by deleting the pod: the workspaces came back and Claude resumed its conversation.

Resuming depends on herdr's Claude hook, which the image installs at every start. If a conversation
doesn't resume, check that this prints `claude: current`:

```bash
kubectl -n remote-herdr exec remote-herdr-0 -- herdr integration status
```

The `preStop` hook stops herdr before the shells die, because a host shutdown can otherwise drop
workspaces that have Claude panes ([herdr#6592](https://github.com/herdrdev/herdr/issues/6592)).

### Maintenance

Each of these restarts the pod, so finish or pause running work first. For a new image tag, the restart
happens as soon as the change is merged, because ArgoCD syncs it automatically.

- **Updating herdr or Claude Code**: bump `HERDR_VERSION` and `HERDR_SHA256`, or `CLAUDE_VERSION`, in
  the image repo's `Dockerfile`. Merging there publishes a new version. Then change the image tag in
  [`statefulset-remote-herdr.yaml`](addons/remote-herdr/statefulset-remote-herdr.yaml). Renovate
  doesn't track this image.
- **Adding or replacing an SSH key**: edit the `authorized_keys` field, sync it, then restart. The key
  file is a `subPath` mount, which
  [never updates in a running pod](https://kubernetes.io/docs/concepts/configuration/secret/):

  ```bash
  kubectl -n remote-herdr annotate externalsecret ssh-authorized-keys force-sync=$(date +%s) --overwrite
  kubectl -n remote-herdr delete pod remote-herdr-0
  ```

Renewing the GHCR token needs no restart, since it's only used to pull the image: update the
1Password item, then force-sync the `ghcr-pull` ExternalSecret the same way.

**Removing the addon** keeps the data: ArgoCD is told not to delete the namespace, so the home
volume's PVC stays until you delete it by hand.

## Bootstrap sequence summary

The order things have to happen in when building this cluster from nothing. After step 5,
cluster changes are git commits; step 6 lists the deliberate exceptions that live outside git.

1. **Talos** — boot each node from Omni installation media so it registers with Omni, put the
   machine IDs in `talos/cluster.yaml`, and `omnictl cluster template sync -f talos/cluster.yaml`.
   That one step creates the cluster with every machine config in this repo — including the
   patches Prometheus and Alloy depend on later (`bind-address: 0.0.0.0` for
   `kube-scheduler`/`kube-controller-manager`, `machine.logging.destinations`, `KmsgLogConfig`) —
   and bootstraps etcd. The healthcheck RBAC in `talos/manifests/` keeps retrying until Longhorn's
   namespace exists. See [Talos Linux installation](#talos-linux-installation) (the original build
   used topf; see the archive commit linked there).
2. **Gateway API CRDs + Cilium** — imperative, from the repo's values file. Nodes go `Ready` here.
   See [Network CNI](#network-cni).
3. **ArgoCD** — imperative, one-time: the repo credential and the pinned upstream `install.yaml`.
   See [Bootstrap (from zero)](#bootstrap-from-zero).
4. **Sealed Secrets key (rebuild only)** — the one piece of secret material in git,
   `addons/external-secrets/sealedsecret-onepassword-sa-token.yaml`, is encrypted to the
   `sealed-secrets` controller's key pair, and the controller generates a fresh pair the first time
   it starts. On a genuine rebuild that new pair can't decrypt the committed file, so **before**
   handing over to GitOps either restore the previous controller's key `Secret` into `kube-system`
   from the backup taken as described under [Installation](#installation), or re-seal the 1Password
   service-account token with the new controller's key. Everything else ESO-managed follows once
   that one Secret decrypts.
5. **Hand over to GitOps** — `kubectl apply -k argocd/ --server-side`. ArgoCD takes over its own
   install, adopts the Cilium release (same chart version and values, so the only diff is the
   `ServiceMonitor`s it now enables), and syncs every other addon in sync-wave order — see the
   [Current Applications](#current-applications) table: CRDs, then `sealed-secrets`/
   `metrics-server`/`kubelet-serving-cert-approver`, `external-secrets`/`reloader`,
   `cert-manager`/`external-dns`/`cloudflared`, `gateway`, `longhorn`, the observability stack,
   `cloudnative-pg`, and finally `kargo` and the hosted apps.
6. **Out-of-band, by design** — what lives outside git: the 1Password items every `ExternalSecret`
   reads, the Cloudflare Tunnel public hostnames, and the ArgoCD GitHub webhook secret (see
   [Forcing an immediate refresh (GitHub webhook)](#forcing-an-immediate-refresh-github-webhook)).

## Development (pre-commit hooks)

This repo uses [pre-commit](https://pre-commit.com/) to catch formatting/lint/schema issues before they
land - install once per clone, then it runs automatically on every commit:

```bash
pre-commit install
```

Check everything now (useful right after cloning, or after pulling changes):

```bash
pre-commit run --all-files
```

The same command runs in CI on every pull request and push to `main`
(`.github/workflows/common.yml`, job `check-pull-request`), and `main`'s branch protection requires
that check to pass before a PR can merge — so a Renovate bump can't land with a manifest that fails
`kubeconform` or values that fail `yamllint`. Admins can bypass the rule, which is how direct pushes
to `main` still work.

What's checked (`.pre-commit-config.yaml`):

- General hygiene - trailing whitespace, end-of-file newlines, merge conflict markers, large files.
- YAML - syntax (`check-yaml`) and style (`yamllint`, config in `.yamllint.yaml`).
- Markdown - auto-formatted with `prettier` (table alignment, etc.), then linted with
  `markdownlint-cli2` (config in `.markdownlint-cli2.yaml`).
- Secrets - `gitleaks` scans staged changes for accidentally committed credentials.
- Kubernetes manifests - every `kustomization.yaml` in the repo gets built (`kubectl kustomize`) and
  validated against the Kubernetes API + CRD schemas with `kubeconform`
  (`scripts/kustomize-validate.sh`). Needs network access (schema/CRD lookups); results are cached in
  `.kubeconform-cache/` (gitignored) after the first run.
