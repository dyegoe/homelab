---
name: pr-triage
description: >-
  Analyze open GitHub pull requests in the homelab repository, assess their
  cluster and GitOps impact, determine the safest merge order, and merge
  approved PRs via gh CLI. Use whenever the user asks to review, triage,
  order, or merge open PRs or Renovate updates.
---

# Homelab PR Triage and Merge Workflow

Follow this runbook to evaluate open pull requests in `dyegoe/homelab`, determine their live cluster impact and safest merge sequence, and merge them after user confirmation.

## 1. Gather Open PRs, Diffs, and Known Issues

1. List all open PRs with CI status and mergeability:

   ```bash
   gh pr list --state open --json number,title,author,headRefName,baseRefName,labels,statusCheckRollup,mergeable,mergeStateStatus,updatedAt
   ```

2. Inspect each PR's release notes, changed files, and diff:

   ```bash
   gh pr view <pr_number> --json number,title,body,files,commits
   gh pr diff <pr_number>
   ```

3. Fetch open GitHub issues to check `known-issue` recheck triggers and active component bugs:

   ```bash
   gh issue list --state open --json number,title,labels,body
   ```

4. **Optional live cluster pre-flight (read-only)**: If `kubernetes` MCP tools are authenticated against context `nodes-k8s-nodes-ee`, inspect `v1/Node`, `argoproj.io/v1alpha1/Application` (in `argocd`), and `longhorn.io/v1beta2/Volume` (in `longhorn-system`) to confirm the cluster is healthy before recommending merges. If Omni OIDC credentials are expired, note that live checks were skipped and continue with static analysis.

## 2. Assess Impact and Compatibility Gates per PR

Evaluate every open PR against these repository-specific rules:

### CI and Mergeability

- Require the `check-pull-request` status check (`Common` workflow: `pre-commit`, `yamllint`, `prettier`, `markdownlint-cli2`, `gitleaks`, `kubeconform`) to have `conclusion: "SUCCESS"` and `mergeable: "MERGEABLE"`.
- Note: `mergeStateStatus: "BLOCKED"` is normal on `main` due to the 1-approval branch protection requirement, which `--admin` bypasses once the user approves merging.

### How Merging Affects the Live Cluster

- **Repo / Docs / CI / Agent Tooling** (`README.md`, `CLAUDE.md`, `.github/`, `.agents/`, `.claude/`, `scripts/`, `renovate.json`, `.pre-commit-config.yaml`): **Zero live cluster impact.** ArgoCD does not sync these paths.
- **ArgoCD Self-Install, Addons, and Tenant Apps** (`argocd/**`, `addons/**`, `apps/**`, `charts/**`): **Immediate live deployment on merge!** Every ArgoCD `Application` runs `syncPolicy.automated: {prune: true, selfHeal: true}`. Merging to `main` triggers reconciliation immediately via webhook or polling.
- **Talos and Kubernetes via Omni** (`talos/**`): **Deferred manual sync.** Merging `talos/cluster.yaml` or `talos/patches/**` does **not** mutate the cluster until the user manually runs `omnictl cluster template sync -f talos/cluster.yaml`. However, `talos/cluster.yaml` is the single source of truth: **never merge an incompatible or unready version into `main`**, because doing so blocks any subsequent `talos/` config sync.

### Hard Compatibility and Architecture Checks

1. **Talos ↔ Kubernetes Support Matrix (`talos/cluster.yaml`)**:
   - Whenever a PR bumps `kubernetes.version` (Renovate's `ghcr.io/siderolabs/kubelet` / `kubernetes (Omni)` PR), verify that the target Kubernetes minor version is officially supported by the `talos.version` currently declared in `talos/cluster.yaml` (consult the SideroLabs Talos Support Matrix).
   - If the running/declared `talos.version` does not support the new Kubernetes minor version, mark the PR **HOLD / DO NOT MERGE** until Talos is upgraded and synced first.
   - Never combine a change to `talos/patches/no-kexec.yaml` with a Talos version upgrade in the same Omni sync (Omni applies pending upgrades before config patches).

2. **Split CRD Applications Must Match and Precede Consumers**:
   - `prometheus-operator-crds` (wave `-8`) precedes `kube-prometheus-stack` (wave `-1`, which sets `crds.enabled: false`). On minor/major `kube-prometheus-stack` bumps, verify in release notes whether Prometheus Operator CRDs changed and ensure `prometheus-operator-crds` is up to date and merged first.
   - `gateway-crds` (wave `-8`) precedes `cilium` (wave `-7`) and `gateway` (wave `-3`).
   - `snapshot-crds` (wave `-8`) precedes `longhorn` (wave `-2`).
   - `cert-manager` (wave `-4`) and `cloudnative-pg` (wave `0`) precede `plugin-barman-cloud` (wave `1`).

3. **Workload Disruption and Stateful Constraints**:
   - Check replica counts, `PodDisruptionBudget`, `topologySpreadConstraints`, and `deploymentStrategy` in `addons/<name>/`.
   - **Grafana (`kube-prometheus-stack`)**: Uses `deploymentStrategy.type: Recreate` because `grafana-restored` is a single `ReadWriteOnce` Longhorn PVC that cannot multi-attach. Any Grafana pod template change causes ~5–15 seconds of Grafana UI downtime.
   - **Cilium**: Watch open `known-issue` entries (e.g., stale `helm` `managedFields` when chart keys are removed; `cilium-operator` Gateway API CRD check during API server restarts).
   - **Longhorn**: Let all Longhorn volumes return to `healthy` after a `longhorn` bump before merging stateful workload bumps (`kube-prometheus-stack`, `loki`, `cloudnative-pg`).

4. **Known-Issue Recheck Triggers**:
   - Cross-check every PR against open issues labeled `known-issue` (and area labels `talos`, `longhorn`, `observability`, `external-secrets`, `kargo`). Call out any recheck trigger fired by a PR (for example, Cilium backports or `external-secrets` bumping `onepassword-sdk-go`).

## 3. Compute the Recommended Merge Order

Order eligible PRs from earliest prerequisite / lowest blast radius to downstream stateful consumers:

| Priority | Category                                 | Examples & Rationale                                                                                                                                                                                                    |
| -------- | ---------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **1**    | Repo, CI, Docs, Agent Skills             | `.github/`, `.agents/`, `.claude/`, `README.md`, `renovate.json` — zero cluster impact                                                                                                                                  |
| **2**    | Low-Risk Stateless Leaf Patch Bumps      | Isolated HA workloads with PDBs / CronJobs (e.g., `cloudflared` patch tag, `snmp-exporter`, `omni-backup-check`) when not blocked by a pending CRD/controller PR                                                        |
| **3**    | ArgoCD Self-Install & Split CRDs         | `argocd` (`-10`), then `gateway-crds`, `snapshot-crds`, `prometheus-operator-crds` (`-8`) — let ArgoCD finish reconciling before downstream addons                                                                      |
| **4**    | Core Infra Addons (Sync-Wave Order)      | `cilium` (`-7`) → `metrics-server` / `sealed-secrets` / `kubelet-serving-cert-approver` (`-6`) → `external-secrets` / `reloader` (`-5`) → `cert-manager` / `external-dns` (`-4`) → `gateway` (`-3`) → `longhorn` (`-2`) |
| **5**    | Stateful Observability, Operators & Apps | `kube-prometheus-stack` / `loki` / `argo-rollouts` (`-1`) → `alloy` / `cloudnative-pg` (`0`) → `plugin-barman-cloud` / `kargo` (`1`) → `charts/tenant` / `apps/*`                                                       |
| **6**    | Deferred Omni Templates (`talos/*`)      | `talos.version` before compatible `kubernetes.version`. Remind the user that merging does not upgrade the cluster and provide `omnictl cluster template diff` / `sync` commands for them to run                         |
| **HOLD** | Blocked or Incompatible PRs              | Failing `check-pull-request`, merge conflicts, unsupported Talos/Kubernetes matrix combinations, or unverified breaking changes                                                                                         |

## 4. Present the Plan and Wait for User Confirmation

Present a structured report containing:

1. **Per-PR Impact Summary**: PR number/title, version delta, files modified, CI status, live rollout mechanism and expected downtime/risk, any triggered `known-issue` items, and verdict (`MERGE` vs `HOLD`).
2. **Recommended Merge Sequence**: Numbered order with rationale for why each PR sits in that position (and why any `HOLD` PR must wait).

**Mandatory Confirmation Gate**: Stop and ask the user for confirmation before executing any `gh pr merge` command, unless the user explicitly instructed you in that exact message to merge specific pre-approved PR numbers immediately.

## 5. Execute Approved Merges Sequentially

Once the user confirms:

1. Ensure the local checkout is on `main` (`git checkout main`) so `--delete-branch` never collides with a checked-out local branch.
2. Merge each approved PR **one at a time** in the approved sequence:

   ```bash
   gh pr merge <pr_number> --admin --squash --delete-branch
   ```

3. Between merges:
   - Verify the remaining approved PRs are still `MERGEABLE` and passing `check-pull-request` (`gh pr view <next_pr> --json mergeable,statusCheckRollup`). If Renovate triggers a rebase, wait for `check-pull-request` to complete before merging.
   - When an earlier PR updates ArgoCD itself, split CRDs, or `longhorn`, allow ArgoCD reconciliation to settle before merging dependent PRs (verify via read-only `kubernetes` MCP tools if authenticated).
4. After the final merge, update the local `main` branch:

   ```bash
   git pull --ff-only
   ```
