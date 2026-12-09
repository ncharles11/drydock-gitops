# Cluster-side acceptance tests (architecture §12)

| File | Criterion | Status |
| :-- | :-- | :-- |
| `netpol.sh` | AC-1 network isolation, including Lookout egress (SSRF) | Passed 2026-12-09 (26 passed, 0 failed) |
| `worker-loss.sh` | AC-4 worker resilience (skeleton) | Not run. Phase 6 |
| `crashloop-pod.yaml` | AC-6 (a) crash-loop alert to Discord | Passed 2026-12-09 (about 4 min 24 s) |
| `../infrastructure/monitoring/alert-rules/tests/` | AC-6 (b) rule unit tests, run in CI | Green in CI |

AC-2 (external scan) and AC-5 (DR drill) live in `drydock-infra`.

Prerequisites for the live tests: `kubectl` access to the cluster over Tailscale, with a kubeconfig file on the operator workstation. Use placeholders in your own notes, never a real kubeconfig path committed to Git.

## `netpol.sh` (AC-1)

Run it from the root of this repository:

```bash
KUBECONFIG=<path-to-kubeconfig> tests/netpol.sh
```

- **What it does:** it creates throwaway probe pods named `ac1-*` in the test namespaces, runs TCP checks with `nc -z`, and deletes the pods on exit. The probe image is `curlimages/curl`, pinned by digest, and the pods satisfy the restricted Pod Security profile. The probes carry the labels of the real clients (Traefik, the LedgerCore app, vmagent, the Lookout backend and frontend), or no labels at all. The Lookout probes use `app.kubernetes.io/component=probe`, so the Lookout Services never send real traffic to them.
- **Retries:** allowed flows retry for up to `ALLOW_WAIT` seconds (default 180). On k3s, a new pod can take about 2 minutes to join the NetworkPolicy allow sets. Blocked ingress flows are tried once with a 3-second timeout, because a lag can only block them. Blocked egress flows (Lookout) retry until refused: the egress rules of a new pod are not programmed in its first seconds, so a lag can only open them; a real leak stays open and fails after `ALLOW_WAIT`. Override the wait with `ALLOW_WAIT=<seconds>`.
- **Exit code:** the number of failed checks. `0` means every check passed.
- **Output:** one `ok` line per check, then a summary line `AC-1: <passed> passed, <failed> failed`.

### The 26 checks

Allowed (4):

| # | Source | Destination | Expected |
| :-- | :-- | :-- | :-- |
| 1 | Traefik probe (`kube-system`, Traefik labels) | `ledgercore` service, `/healthz` on port 80 | HTTP 200 |
| 2 | LedgerCore app label (`ledgercore`) | `ledgercore-db-rw` on 5432 | Open |
| 3 | LedgerCore app label (`ledgercore`) | `ledgercore-redis` on 6379 | Open |
| 4 | vmagent (`monitoring`, vmagent label) | LedgerCore database pod, metrics port 9187 | Open |

Blocked (9):

| # | Source | Destination |
| :-- | :-- | :-- |
| 5 | `default` namespace | `ledgercore` service on 80 |
| 6 | `default` namespace | `ledgercore-db-rw` on 5432 |
| 7 | `default` namespace | `ledgercore-redis` on 6379 |
| 8 | `lookout` namespace | `ledgercore` service on 80 |
| 9 | `lookout` namespace | `ledgercore-db-rw` on 5432 |
| 10 | `ledgercore` pod without the app label | `ledgercore-db-rw` on 5432 |
| 11 | `ledgercore` pod without the app label | `ledgercore-redis` on 6379 |
| 12 | `kube-system` pod not labelled Traefik | `ledgercore` service on 80 |
| 13 | `monitoring` pod not labelled vmagent | LedgerCore database pod, metrics port 9187 |

Lookout, allowed (5):

| # | Source | Destination | Expected |
| :-- | :-- | :-- | :-- |
| 14 | Traefik probe | `lookout-backend` service, `/healthz` on port 80 | HTTP 200 |
| 15 | Traefik probe | `lookout-frontend` service, `/healthz` on port 80 | HTTP 200 |
| 16 | vmagent | Lookout database pod, metrics port 9187 | Open |
| 17 | Lookout backend label | `lookout-db-rw` on 5432 | Open |
| 18 | Lookout backend label | Public Internet, `1.1.1.1` on 443 (the prober's job) | Open |

Lookout, blocked (8):

| # | Source | Destination |
| :-- | :-- | :-- |
| 19 | `default` namespace | `lookout-backend` service on 80 |
| 20 | `default` namespace | `lookout-db-rw` on 5432 |
| 21 | `lookout` pod without the app label | `lookout-db-rw` on 5432 |
| 22 | Lookout backend label | OCI instance metadata `169.254.169.254` on 80 (SSRF) |
| 23 | Lookout backend label | Kubernetes API service IP on 443 (SSRF) |
| 24 | Lookout backend label | `ledgercore-db-rw` on 5432 |
| 25 | Lookout frontend label | `1.1.1.1` on 443 (no egress at all) |
| 26 | Lookout frontend label | Lookout database pod IP on 5432 (no egress at all) |

**Result of 2026-12-09:** 13 passed, 0 failed, 17 s (LedgerCore only). After the Lookout deployment: 26 passed, 0 failed, 29 s.

Before this rewrite, the script was broken: the app image has no `curl` or `pg_isready`, the `lookout` service did not exist, and `/` returns 404.

## `worker-loss.sh` (AC-4)

Skeleton only. It is not run yet. The full procedure (HTTP and database write probers, hard stop of the worker that holds the CNPG primary, measured failover time) is planned for Phase 6.

## `crashloop-pod.yaml` (AC-6 a)

Crash-loop alert to Discord. The manifest creates a namespace `alert-test` and a pod that exits with code 1 in a loop.

```bash
kubectl apply -f tests/crashloop-pod.yaml
# Note the time of creation, then wait for the PodCrashLooping message on Discord.
# Record the Discord message timestamp.
kubectl delete namespace alert-test
# Wait for the resolved message on Discord and record it.
```

The target is a Discord message less than 5 minutes after the pod is created. The alert rule `PodCrashLooping` (`alert-rules/pods.yaml`) has `for: 1m`, and vmalert evaluates every 30 s.

**Result of 2026-12-09:** pod created 10:03:36Z, alert in Alertmanager 10:07:30Z, Discord message 10:08Z (about 4 min 24 s). The Discord timestamps have minute precision. The resolved message arrived about 3 min after the pod was deleted.

## Alert rule unit tests (AC-6 b)

These run in CI (`.github/workflows/validate.yml`) with `vmalert-tool` v1.156.0. They cover the backup-freshness rule `CNPGBackupStale` (4 cases) and the R-18 rule `NodeIdleReclamationRisk` (3 scenarios). To run them locally with the same steps as CI, you need Docker and `yq`:

```bash
cd infrastructure/monitoring/alert-rules/tests
mkdir -p .generated
yq '.spec' ../backups.yaml > .generated/backups.rules.yaml
yq '.spec' ../reclamation.yaml > .generated/reclamation.rules.yaml
for t in backup-freshness.test.yaml reclamation.test.yaml; do
  docker run --rm -v "$PWD:/t" -w /t --entrypoint /vmalert-tool-prod \
    victoriametrics/vmalert-tool:v1.156.0 unittest --files="$t"
done
```

The end-to-end Discord test of the 24 h freshness rule, with the threshold temporarily lowered to 5 min through Git, is specified in the architecture document (§10.2, Q-13). It is not recorded as run yet.
