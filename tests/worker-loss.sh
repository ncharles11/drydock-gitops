#!/usr/bin/env bash
# AC-4 worker resilience (architecture §9.3, §12). SKELETON.
# Expected: apps stay available; CNPG failover < 30 s; loss near zero
# (in-flight transactions only); AnomaCheck Running elsewhere within ~6 min.
set -euo pipefail

PRIMARY_POD=$(kubectl -n ledgercore get cluster ledgercore-db -o jsonpath='{.status.currentPrimary}')
NODE=$(kubectl -n ledgercore get pod "$PRIMARY_POD" -o jsonpath='{.spec.nodeName}')
echo "CNPG primary ${PRIMARY_POD} runs on ${NODE}"
[[ "$NODE" == k3s-master ]] && { echo "Primary is on the master; pick the scenario by hand."; exit 2; }

# TODO: start the HTTP prober (1 req/s on LedgerCore and Lookout) and the DB
# write prober (numbered row every 100 ms) in the background, logging timestamps.

# TODO: hard-stop the worker through the OCI CLI (operator credentials):
#   oci compute instance action --action STOP --instance-id <ocid of $NODE>
echo "Stop ${NODE} now (hard stop), then press Enter"; read -r

# TODO: compute the write gap (failover time) and missing row numbers from
# the prober logs; assert gap < 30 s.
kubectl -n anomacheck wait --for=condition=Ready pod -l app.kubernetes.io/name=anomacheck --timeout=420s
echo "AnomaCheck Ready again; record timings in the DR report."
