#!/usr/bin/env bash
# AC-1 network isolation (architecture §12). Exit code = number of failed checks.
#
# Throwaway probe pods carry the labels of the real clients (Traefik, the
# LedgerCore app, vmagent) or no labels at all, and test TCP reachability with
# `nc -z`. The app image ships no network tools, so it is not used.
#
#   allowed  traefik (kube-system)      -> ledgercore:80 /healthz (HTTP 200)
#   allowed  ledgercore app label       -> ledgercore-db-rw:5432, ledgercore-redis:6379
#   allowed  vmagent (monitoring)       -> ledgercore-db pod :9187 (metrics)
#   blocked  default namespace          -> ledgercore:80, db:5432, redis:6379
#   blocked  lookout namespace          -> ledgercore:80, db:5432
#   blocked  ledgercore, no app label   -> db:5432, redis:6379
#   blocked  kube-system, not traefik   -> ledgercore:80
#   blocked  monitoring, not vmagent    -> ledgercore-db pod :9187
#
# Lookout (Phase 5), ingress:
#   allowed  traefik (kube-system)      -> lookout-backend:80, lookout-frontend:80 /healthz
#   allowed  vmagent (monitoring)       -> lookout-db pod :9187
#   blocked  default namespace          -> lookout-backend:80, lookout-db-rw:5432
#   blocked  lookout, no app label      -> lookout-db-rw:5432
# Lookout egress (SSRF defence in depth). The probes carry the app name label
# but component=probe, so the Services never route real traffic to them:
#   allowed  backend label  -> lookout-db-rw:5432, public Internet (1.1.1.1:443)
#   blocked  backend label  -> OCI metadata 169.254.169.254:80, Kubernetes API,
#                              ledgercore-db-rw:5432
#   blocked  frontend label -> 1.1.1.1:443, lookout-db pod :5432 (no egress at all;
#                              IPs, since DNS is blocked too)
#
# Allowed checks retry for up to ALLOW_WAIT seconds: on k3s, a new pod can take
# about 2 min to be added to the NetworkPolicy allow sets (observed in Phase 3).
# Blocked INGRESS checks are tried once with a short timeout (a lag can only
# block). Blocked EGRESS checks retry until refused: the egress rules of a new
# pod are not programmed yet in its first seconds, so a lag can only OPEN; a
# real leak stays open and fails after ALLOW_WAIT.
#
# Usage: KUBECONFIG=... tests/netpol.sh   (creates pods named ac1-*, deleted on exit)
set -uo pipefail

IMAGE="curlimages/curl:8.17.0@sha256:935d9100e9ba842cdb060de42472c7ca90cfe9a7c96e4dacb55e79e560b3ff40"
ALLOW_WAIT="${ALLOW_WAIT:-180}"
NC_TIMEOUT=3
SVC=svc.cluster.local
APP="ledgercore.ledgercore.${SVC}"
DB="ledgercore-db-rw.ledgercore.${SVC}"
REDIS="ledgercore-redis.ledgercore.${SVC}"
LK_BACKEND="lookout-backend.lookout.${SVC}"
LK_FRONTEND="lookout-frontend.lookout.${SVC}"
LK_DB="lookout-db-rw.lookout.${SVC}"

fail=0
pass=0
created=()

cleanup() {
  local p
  for p in "${created[@]}"; do
    kubectl -n "${p%%/*}" delete pod "${p##*/}" --now --ignore-not-found >/dev/null 2>&1 &
  done
  wait
}
trap cleanup EXIT

# probe <namespace> <name> <labels or ""> : start a restricted-PSS compliant pod.
probe() {
  local ns=$1 name=$2 labels=$3
  local overrides
  overrides=$(cat <<EOF
{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":100,"seccompProfile":{"type":"RuntimeDefault"}},
"containers":[{"name":"$name","image":"$IMAGE","command":["sleep","900"],
"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},"readOnlyRootFilesystem":true},
"resources":{"requests":{"cpu":"10m","memory":"16Mi"},"limits":{"cpu":"100m","memory":"32Mi"}}}]}}
EOF
)
  kubectl -n "$ns" run "$name" --image="$IMAGE" --restart=Never ${labels:+--labels="$labels"} \
    --overrides="$overrides" >/dev/null || { echo "FAIL: cannot create probe $ns/$name"; fail=$((fail+1)); return 1; }
  created+=("$ns/$name")
}

tcp() { kubectl -n "$1" exec "$2" -- nc -z -w "$NC_TIMEOUT" "$3" "$4" >/dev/null 2>&1; }

expect_open() {   # <ns> <pod> <host> <port> <description>
  local deadline=$((SECONDS + ALLOW_WAIT))
  until tcp "$1" "$2" "$3" "$4"; do
    if (( SECONDS >= deadline )); then echo "FAIL  allowed flow refused: $5"; fail=$((fail+1)); return; fi
    sleep 5
  done
  echo "ok    allowed: $5"; pass=$((pass+1))
}

expect_closed() { # <ns> <pod> <host> <port> <description>
  if tcp "$1" "$2" "$3" "$4"; then echo "FAIL  forbidden flow open: $5"; fail=$((fail+1))
  else echo "ok    blocked: $5"; pass=$((pass+1)); fi
}

expect_closed_eventually() { # <ns> <pod> <host> <port> <description> (egress)
  local deadline=$((SECONDS + ALLOW_WAIT))
  while tcp "$1" "$2" "$3" "$4"; do
    if (( SECONDS >= deadline )); then echo "FAIL  forbidden flow open: $5"; fail=$((fail+1)); return; fi
    sleep 5
  done
  echo "ok    blocked: $5"; pass=$((pass+1))
}

expect_http200() { # <ns> <pod> <url> <description>
  local deadline=$((SECONDS + ALLOW_WAIT)) code
  while :; do
    code=$(kubectl -n "$1" exec "$2" -- curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$3" 2>/dev/null)
    [[ "$code" == 200 ]] && { echo "ok    allowed: $4 (HTTP 200)"; pass=$((pass+1)); return; }
    if (( SECONDS >= deadline )); then echo "FAIL  $4: HTTP ${code:-none}"; fail=$((fail+1)); return; fi
    sleep 5
  done
}

DB_POD_IP=$(kubectl -n ledgercore get pod -l cnpg.io/cluster=ledgercore-db,cnpg.io/instanceRole=primary \
  -o jsonpath='{.items[0].status.podIP}')
[[ -n "$DB_POD_IP" ]] || { echo "FAIL: ledgercore-db primary not found"; exit 1; }
LK_DB_POD_IP=$(kubectl -n lookout get pod -l cnpg.io/cluster=lookout-db,cnpg.io/instanceRole=primary \
  -o jsonpath='{.items[0].status.podIP}')
[[ -n "$LK_DB_POD_IP" ]] || { echo "FAIL: lookout-db primary not found"; exit 1; }
K8S_API=$(kubectl -n default get svc kubernetes -o jsonpath='{.spec.clusterIP}')

echo "Starting probe pods..."
probe kube-system ac1-traefik     "app.kubernetes.io/name=traefik"
probe kube-system ac1-kubesys     ""
probe ledgercore  ac1-app         "app.kubernetes.io/name=ledgercore"
probe ledgercore  ac1-nolabel     ""
probe monitoring  ac1-vmagent     "app.kubernetes.io/name=vmagent"
probe monitoring  ac1-monitoring  ""
probe default     ac1-default     ""
probe lookout     ac1-lookout     ""
probe lookout     ac1-lk-backend  "app.kubernetes.io/name=lookout,app.kubernetes.io/component=probe"
probe lookout     ac1-lk-frontend "app.kubernetes.io/name=lookout-frontend,app.kubernetes.io/component=probe"
for p in "${created[@]}"; do
  kubectl -n "${p%%/*}" wait --for=condition=Ready "pod/${p##*/}" --timeout=120s >/dev/null \
    || { echo "FAIL: probe $p not Ready"; fail=$((fail+1)); }
done

echo "Allowed flows"
expect_http200 kube-system ac1-traefik "http://${APP}/healthz"  "traefik -> ledgercore:80"
expect_open    ledgercore  ac1-app     "$DB"         5432       "ledgercore app -> ledgercore-db-rw:5432"
expect_open    ledgercore  ac1-app     "$REDIS"      6379       "ledgercore app -> ledgercore-redis:6379"
expect_open    monitoring  ac1-vmagent "$DB_POD_IP"  9187       "vmagent -> ledgercore-db metrics :9187"

echo "Blocked flows"
expect_closed default     ac1-default    "$APP"        80   "default namespace -> ledgercore:80"
expect_closed default     ac1-default    "$DB"         5432 "default namespace -> ledgercore-db-rw:5432"
expect_closed default     ac1-default    "$REDIS"      6379 "default namespace -> ledgercore-redis:6379"
expect_closed lookout     ac1-lookout    "$APP"        80   "lookout namespace -> ledgercore:80"
expect_closed lookout     ac1-lookout    "$DB"         5432 "lookout namespace -> ledgercore-db-rw:5432"
expect_closed ledgercore  ac1-nolabel    "$DB"         5432 "ledgercore pod without app label -> ledgercore-db-rw:5432"
expect_closed ledgercore  ac1-nolabel    "$REDIS"      6379 "ledgercore pod without app label -> ledgercore-redis:6379"
expect_closed kube-system ac1-kubesys    "$APP"        80   "kube-system pod not labelled traefik -> ledgercore:80"
expect_closed monitoring  ac1-monitoring "$DB_POD_IP"  9187 "monitoring pod not labelled vmagent -> ledgercore-db :9187"

echo "Lookout, allowed flows"
expect_http200 kube-system ac1-traefik    "http://${LK_BACKEND}/healthz"  "traefik -> lookout-backend:80"
expect_http200 kube-system ac1-traefik    "http://${LK_FRONTEND}/healthz" "traefik -> lookout-frontend:80"
expect_open    monitoring  ac1-vmagent    "$LK_DB_POD_IP" 9187 "vmagent -> lookout-db metrics :9187"
expect_open    lookout     ac1-lk-backend "$LK_DB"        5432 "lookout backend -> lookout-db-rw:5432"
expect_open    lookout     ac1-lk-backend 1.1.1.1         443  "lookout backend -> public Internet 1.1.1.1:443"

echo "Lookout, blocked flows"
expect_closed  default     ac1-default    "$LK_BACKEND"   80   "default namespace -> lookout-backend:80"
expect_closed  default     ac1-default    "$LK_DB"        5432 "default namespace -> lookout-db-rw:5432"
expect_closed  lookout     ac1-lookout    "$LK_DB"        5432 "lookout pod without app label -> lookout-db-rw:5432"
expect_closed_eventually lookout ac1-lk-backend 169.254.169.254 80  "lookout backend -> OCI metadata 169.254.169.254:80 (SSRF)"
expect_closed_eventually lookout ac1-lk-backend "$K8S_API"      443 "lookout backend -> Kubernetes API ${K8S_API}:443 (SSRF)"
expect_closed_eventually lookout ac1-lk-backend "$DB"           5432 "lookout backend -> ledgercore-db-rw:5432"
expect_closed_eventually lookout ac1-lk-frontend 1.1.1.1        443  "lookout frontend -> 1.1.1.1:443 (no egress)"
expect_closed_eventually lookout ac1-lk-frontend "$LK_DB_POD_IP" 5432 "lookout frontend -> lookout-db pod :5432 (no egress)"

echo "AC-1: ${pass} passed, ${fail} failed"
exit "$fail"
