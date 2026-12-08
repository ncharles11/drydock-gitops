# Cluster-side acceptance tests (architecture §12)

| File | Criterion |
| :-- | :-- |
| `netpol.sh` | AC-1 network isolation |
| `worker-loss.sh` | AC-4 worker resilience (skeleton) |
| `crashloop-pod.yaml` | AC-6 (a) crash-loop alert to Discord |
| `../infrastructure/monitoring/alert-rules/tests/` | AC-6 (b) freshness rule unit test, run in CI |

AC-2 (external scan) and AC-5 (DR drill) live in `drydock-infra`.
