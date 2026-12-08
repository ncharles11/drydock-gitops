#!/usr/bin/env bash
# AC-1 network isolation (architecture §12). Non-zero exit on any mismatch.
#   (a) ledgercore -> lookout service: must time out or be refused
#   (b) Traefik-labelled pod in kube-system -> ledgercore service: must return 200
#   (c) ledgercore -> its own DB (ledgercore-db-rw:5432): must succeed
set -euo pipefail
fail=0
LC_POD=$(kubectl -n ledgercore get pod -l app.kubernetes.io/name=ledgercore -o jsonpath='{.items[0].metadata.name}')

echo "(a) ledgercore -> lookout (expect blocked)"
if kubectl -n ledgercore exec "$LC_POD" -- curl -s --max-time 5 -o /dev/null http://lookout.lookout.svc.cluster.local/; then
  echo "FAIL: cross-namespace flow allowed"; fail=1
else echo "ok: blocked"; fi

echo "(b) traefik-labelled pod -> ledgercore (expect 200)"
code=$(kubectl -n kube-system run "netpol-probe-$RANDOM" --rm -i --restart=Never \
  --labels=app.kubernetes.io/name=traefik --image=curlimages/curl:8.17.0 -- \
  curl -s --max-time 5 -o /dev/null -w '%{http_code}' http://ledgercore.ledgercore.svc.cluster.local/ || true)
if [[ "$code" == *200* ]]; then
  echo "ok: 200"
else
  echo "FAIL: got ${code}"; fail=1
fi

echo "(c) ledgercore -> ledgercore-db-rw:5432 (expect reachable)"
# TODO: the app image must ship pg_isready, or use a debug container instead.
if kubectl -n ledgercore exec "$LC_POD" -- pg_isready -h ledgercore-db-rw -p 5432; then
  echo "ok: reachable"
else echo "FAIL: app cannot reach its DB"; fail=1; fi

exit "$fail"
