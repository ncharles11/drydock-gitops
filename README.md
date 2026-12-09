# drydock-gitops

> Declarative GitOps source of truth for the Drydock k3s platform on Oracle Cloud Always Free, reconciled by Argo CD.

## Overview

Drydock is a small Kubernetes platform built on k3s and run entirely on Oracle Cloud Infrastructure (OCI) Always Free resources: three ARM64 Ampere A1 nodes in region `eu-marseille-1` (one `k3s-master` with 2 OCPU and 8 GB, two workers with 1 OCPU and 8 GB each). No pay-as-you-go spend is involved; the only recurring cost is the domain, budgeted at about EUR 10 per year.

Every component is declared in this repository and applied by Argo CD using the App of Apps pattern. Argo CD watches the `main` branch and syncs the cluster to it. Images are built and tested in the application repository, and their digests are committed here by CI. Secrets are stored encrypted with SOPS and age, and are decrypted only inside the Argo CD repo-server.

The repository is public and serves as a reference for running a GitOps platform on free-tier infrastructure. The live application is described in [Usage](#usage).

## Architecture

### High-level view

```mermaid
flowchart TD
    subgraph Internet
        Users["Internet users"]
        DNS["DNS wildcard<br/>*.drydock.nrcde.xyz (Porkbun)"]
        LE["Let's Encrypt<br/>ACME HTTP-01"]
        Discord["Discord webhook<br/>alert channel"]
    end

    subgraph GitHub
        AppRepo["ncharles11/ledgercore<br/>application repository"]
        GHA["GitHub Actions<br/>ubuntu-24.04-arm"]
        GHCR[("GHCR<br/>ghcr.io/ncharles11/ledgercore")]
        Bot["GitHub App gitops-bot<br/>contents:write on drydock-gitops only"]
        GitOpsRepo["drydock-gitops<br/>main branch"]
        InfraRepo["drydock-infra<br/>cnpg-timescaledb workflow"]
    end

    subgraph Tailscale
        Admin["Admin laptop"]
        Tailnet["Tailscale tailnet<br/>tag:drydock-node"]
    end

    subgraph OCI["OCI eu-marseille-1"]
        ReservedIP["Reserved public IP<br/>on k3s-master, ports 80 and 443 only"]
        subgraph VCN["VCN"]
            subgraph K3s["k3s cluster: 1 server, 2 agents"]
                Master["k3s-master<br/>2 OCPU / 8 GB, ServiceLB"]
                Workers["k3s-worker-1 and k3s-worker-2<br/>1 OCPU / 8 GB each, egress-only public IP"]
                Traefik["Traefik<br/>kube-system"]
                ArgoCD["Argo CD<br/>argocd"]
                CertMgr["cert-manager<br/>cert-manager"]
                CNPGOp["CloudNativePG operator<br/>cnpg-system"]
                subgraph LedgerNS["ledgercore namespace"]
                    API["LedgerCore API x2"]
                    Worker["Celery worker with beat x1"]
                    Redis["Redis<br/>ephemeral broker"]
                    Migrate["Alembic migration Job<br/>PreSync hook"]
                    DB[("CNPG ledgercore-db<br/>2 instances")]
                end
                Planned["Lookout and AnomaCheck<br/>planned, Phase 5"]:::planned
                subgraph MonitoringNS["monitoring namespace"]
                    VMAgent["vmagent + vmalert<br/>30 s rule evaluation"]
                    VM[("VictoriaMetrics<br/>15 d retention")]
                    AM["Alertmanager<br/>Discord receiver"]
                    Grafana["Grafana<br/>ClusterIP only"]
                end
                subgraph LoggingNS["logging namespace"]
                    Alloy["Grafana Alloy<br/>DaemonSet"]
                    Loki[("Loki<br/>7 d retention")]
                end
                Ballast["idle-guard<br/>memory ballast on workers<br/>TEMPORARY, R-18"]
            end
        end
    end

    subgraph ObjStore["OCI Object Storage, S3-compatible API"]
        BucketL[("drydock-backup-ledgercore")]
        BucketLk[("drydock-backup-lookout<br/>planned, Phase 5")]:::planned
        BucketTF[("drydock-tfstate<br/>OpenTofu state, encrypted")]
    end

    Users -->|"DNS lookup"| DNS
    DNS -->|"resolves to"| ReservedIP
    Users -->|"HTTPS"| ReservedIP
    ReservedIP --> Traefik
    Traefik -->|"Ingress ledgercore.drydock.nrcde.xyz"| API

    Admin -->|"Tailscale"| Tailnet
    Tailnet -->|"SSH and Kubernetes API 6443, tailnet only"| Master
    Tailnet -->|"SSH, tailnet only"| Workers

    CertMgr -->|"ACME HTTP-01 through Traefik"| LE

    AppRepo -->|"push"| GHA
    GHA -->|"tests, lint, arm64 build, Trivy gate, push by SHA"| GHCR
    GHA -->|"short-lived token"| Bot
    Bot -->|"commit image digest"| GitOpsRepo
    GitOpsRepo -->|"polled every 3 min"| ArgoCD
    GitOpsRepo -->|"SOPS secrets, decrypted by KSOPS"| ArgoCD
    ArgoCD -->|"sync"| API
    GHCR -->|"image pull by digest"| API
    InfraRepo -->|"builds TimescaleDB image"| GHCR

    API -->|"REDIS_URL"| Redis
    Worker -->|"Celery broker"| Redis
    API -->|"SQL"| DB
    Worker -->|"SQL"| DB
    Migrate -->|"alembic upgrade head"| DB
    CNPGOp -->|"manages"| DB
    DB -->|"WAL archive and base backups, Barman Cloud Plugin"| BucketL
    DB -.->|"planned"| BucketLk
    Admin -->|"OpenTofu state"| BucketTF

    VMAgent -->|"scrape metrics"| API
    VMAgent -->|"scrape database metrics :9187"| DB
    VMAgent -->|"remote write"| VM
    VM -->|"alert rules"| AM
    AM -->|"alerts via Discord webhook"| Discord
    Grafana -->|"datasource"| VM
    Grafana -->|"datasource"| Loki
    Alloy -->|"reads pod logs via the Kubernetes API, pushes to Loki"| Loki
    Tailnet -->|"kubectl port-forward to Grafana"| Grafana

    classDef planned stroke-dasharray:5 5,fill:#ffffff,color:#555555
```

Notes:

- The k3s server uses an SQLite datastore (single server, no HA control plane). The Kubernetes API is not exposed to the Internet and is reached over Tailscale.
- Ports 22 and 6443 are closed to the Internet. Only 80 and 443 are open, on the master's reserved public IP.
- Argo CD is reachable only through Tailscale, so it polls Git instead of receiving webhooks.

### Deployment flow

```mermaid
sequenceDiagram
    autonumber
    actor Dev as Developer
    participant App as ledgercore app repo
    participant CI as GitHub Actions arm64
    participant GHCR as GHCR
    participant Bot as gitops-bot GitHub App
    participant Git as drydock-gitops main
    participant Argo as Argo CD
    participant K8s as k3s cluster

    Dev->>App: git push
    App->>CI: trigger workflow
    CI->>CI: tests and lint
    CI->>CI: native arm64 build
    CI->>CI: Trivy gate before push
    CI->>GHCR: push image tagged by SHA
    CI->>Bot: request short-lived token
    Bot->>Git: commit image digest (kustomize edit set image)
    Note over Argo,Git: polling every 3 min, no webhook
    Argo->>Git: fetch main
    Argo->>K8s: PreSync Job runs alembic upgrade head
    Argo->>K8s: rolling update of API and worker
    K8s->>GHCR: pull image by digest
```

## Tech Stack

| Area | Technology | Version or detail |
| :-- | :-- | :-- |
| Platform | k3s on OCI Ubuntu ARM64 nodes | Single server, 2 agents |
| GitOps | Argo CD (Helm chart `argo-cd`) | Chart 10.18.2, Argo CD v3.6.2 |
| Secrets | SOPS with age, KSOPS Kustomize plugin | KSOPS v4.5.1 |
| Ingress | Traefik (k3s bundled) | Ports 80 and 443 |
| Certificates | cert-manager | v1.21.3, Let's Encrypt prod and staging issuers |
| Database | CloudNativePG operator | Chart 0.29.2, operator 1.30.2, PostgreSQL 18.4 image |
| Backups | Barman Cloud Plugin | Object Storage through the S3-compatible API |
| Cache and broker | Redis | 8.4 (ephemeral) |
| Application | LedgerCore (Python: uvicorn, Alembic, Celery) | Published as `ghcr.io/ncharles11/ledgercore` |
| CI | GitHub Actions on `ubuntu-24.04-arm` | Kustomize v5.8.3 in `validate.yml` |
| Infrastructure as code | OpenTofu and Ansible | Maintained in `drydock-infra` |
| Access | Tailscale | Tailnet tag `tag:drydock-node` |
| Observability | VictoriaMetrics, Grafana, Loki, Alloy, Alertmanager (Discord) | victoria-metrics-k8s-stack 0.98.1 (VictoriaMetrics v1.156.0), Loki 7.7.0, Alloy 1.16.0 |
| Idle-capacity guard | Memory ballast DaemonSet (`idle-guard`) | Temporary, workers only (R-18) |

## Prerequisites

This repository is applied to a cluster built by `drydock-infra`. To deploy your own copy you need:

- An OCI account with the Always Free resources in `eu-marseille-1`
- A domain whose DNS can host a wildcard record
- OpenTofu 1.13.x, OCI CLI, Ansible core, SOPS, age, Helm, kubectl, and Tailscale on the operator workstation (see `drydock-infra`)
- An age key pair, with the private key kept outside Git

## Installation

1. Build the nodes and the k3s cluster with `drydock-infra` (persistent stack, compute stack, Ansible). The steps are in the `drydock-infra` README.
2. Replace every placeholder in the `*.enc.yaml` files with real values, then encrypt them in place:

   ```bash
   sops --encrypt --in-place path/to/file.enc.yaml
   ```

3. From the root of `drydock-infra`, bootstrap Argo CD and apply the root Application once:

   ```bash
   KUBECONFIG=<path-to-kubeconfig> GITOPS_DIR=<path-to-drydock-gitops> SOPS_AGE_KEY_FILE=<path-to-age-key> ./scripts/bootstrap-argocd.sh
   ```

   The age private key is created in the cluster as the `sops-age` Secret out of band and is never committed.

4. Argo CD then syncs the `root` Application, which creates the child Applications listed in `clusters/prod/kustomization.yaml`.

## Configuration

### Environment variables

Settings are provided to the LedgerCore pods through `apps/ledgercore/app/base/configmap.yaml` and Secrets.

| Variable | Source | Purpose |
| :-- | :-- | :-- |
| `REDIS_URL` | ConfigMap `ledgercore-config` | Redis broker, `redis://ledgercore-redis:6379/0` |
| `HOME`, `XDG_CACHE_HOME` | ConfigMap `ledgercore-config` | Writable paths on the read-only root filesystem |
| `DATABASE_URL` | Secret `ledgercore-db-app` (generated by CloudNativePG) | PostgreSQL connection string |
| `SECRET_KEY` | Secret `ledgercore-app-secrets` (SOPS-encrypted) | Application secret |

### Secrets

Every `*.enc.yaml` file holds a Secret. They are committed as placeholders. The SOPS rules are in `.sops.yaml`, and the decryption key is held only by the Argo CD repo-server (see [Architecture](#architecture)). Never commit a decrypted `*.dec.yaml` file; the `.gitignore` excludes them.

### Application version

The image is pinned by digest in each `overlays/prod/kustomization.yaml`. CI writes the digest. Tags such as `:latest` are not used.

## Usage

The LedgerCore API is deployed at:

| Endpoint | Description |
| :-- | :-- |
| `https://ledgercore.drydock.nrcde.xyz/docs` | Interactive OpenAPI UI |
| `https://ledgercore.drydock.nrcde.xyz/healthz` | Liveness: process only, does not check the database |
| `https://ledgercore.drydock.nrcde.xyz/readyz` | Readiness: checks the database |

## API Reference

The API is served by LedgerCore. No OpenAPI file is stored in this repository. The live schema is available at `/docs` on the endpoint above.

## Repository Layout

```text
drydock-gitops/
├── .github/workflows/validate.yml   CI: render all kustomizations, unit-test alert rules
├── bootstrap/
│   ├── argocd-values.yaml          Argo CD Helm values (KSOPS, health check for Applications)
│   └── root-app.yaml               Root Application, applied once by bootstrap-argocd.sh
├── clusters/prod/
│   ├── kustomization.yaml          Enabled Applications, grouped by sync wave
│   ├── infrastructure/             One Application per platform component
│   └── apps/                       One Application per workload and database
├── infrastructure/                 Helm values and manifests for the platform components
│   ├── argocd/  cert-manager/ (issuers/)  cloudnative-pg/  barman-cloud-plugin/
│   ├── namespaces/  traefik/  logging/ (Loki and Alloy values)  idle-guard/ (temporary, R-18)
│   ├── monitoring/                 VictoriaMetrics stack values, alert-rules/ (+ tests/), scrapes/, dashboards/, secrets/
├── apps/
│   ├── _components/                Shared Kustomize components
│   │   ├── netpol-baseline/        Default-deny ingress and allow rules
│   │   ├── governance/             LimitRange and ResourceQuota
│   │   ├── issuer-prod/            Switches Ingress to letsencrypt-prod
│   │   └── issuer-staging/         Switches Ingress to letsencrypt-staging
│   ├── ledgercore/
│   │   ├── app/                    base/ and overlays/prod (Deployment, Service, Ingress, PDB, Job)
│   │   └── db/                     base/ and overlays/prod, overlays/dr (CNPG Cluster, ObjectStore, ScheduledBackup)
│   ├── lookout/                    Same layout as ledgercore (not yet enabled)
│   └── anomacheck/                 app/ only (not yet enabled)
└── tests/                          Cluster-side acceptance checks (AC-1, AC-4, AC-6)
```

## Sync Waves

Argo CD applies Applications in wave order. Each Application waits for the previous wave to be healthy.

| Wave | Applications | Purpose |
| :-- | :-- | :-- |
| -1 | `argocd` (self-managed), `namespaces` | Argo CD adopts its own Helm release; namespaces are created |
| 0 | `cert-manager`, `cloudnative-pg` | Operators and CRDs |
| 1 | `cluster-issuers`, `barman-cloud-plugin` | ClusterIssuers and the backup plugin |
| 2 | `traefik-config`, `monitoring`, `logging`, `idle-guard` | Traefik customisation; VictoriaMetrics stack with Alertmanager and Discord; Loki and Alloy; memory ballast on the workers (temporary, R-18) |
| 3 | `ledgercore-db` | CloudNativePG cluster for LedgerCore |
| 4 | `ledgercore` | Application |

Not yet enabled (commented in `clusters/prod/kustomization.yaml`): `lookout`, `lookout-db` and `anomacheck` (Phase 5).

Database Applications (`ledgercore-db`, and `lookout-db` when enabled) have `prune: false`. A Git mistake must never delete a CloudNativePG cluster.

## Deployment Flow

The measured result of the Phase 3 acceptance test (AC-3), from a `git push` to the new version serving traffic. That run did not use a continuous probe. Phase 4 measured zero downtime under a continuous probe, after a 10-second `preStop` sleep was added to the LedgerCore Deployment so that Traefik stops routing to terminating pods (see Results):

| Step | Time |
| :-- | :-- |
| Push to `main` at 18:01:58 UTC | 0 |
| CI green and `gitops-bot` commit | About 3 min |
| Argo CD picks up the commit (polling) | About 5.5 min after the push |
| PreSync migration Job (`alembic upgrade head`) | 19 s |
| Rolling update | About 15 s |
| **Total, push to production** | **About 9.5 min** |

## Disaster Recovery

The database is restored through Git using the `dr/` overlay of the database Application (for example `apps/ledgercore/db/overlays/dr`):

1. In one explicit commit, set a new timestamped `serverName` in `apps/<app>/db/overlays/dr/cluster-patch.yaml`. Never reuse a `serverName`.
2. Repoint `clusters/prod/apps/<app>-db.yaml` from `overlays/prod` to `overlays/dr`.
3. Before syncing, check that the target archive is empty.
4. Set the recovery `database` and `owner` explicitly. Without them, CloudNativePG creates an empty `app` database.
5. Take a base backup right after the recovery.

Measured in Phase 2: the LedgerCore database was rebuilt from Object Storage in **1 min 48 s**.

For the full runbook, see the architecture document.

## Results

| Item | Target | Measured | Status |
| :-- | :-- | :-- | :-- |
| Argo CD sync of 9 Applications | n/a | About 3 min | Measured |
| CloudNativePG failover (primary lost) | < 30 s | 21.4 s, with `primaryLease` 10/7/1 | Met |
| DR restore of `ledgercore-db` from Object Storage | n/a | 1 min 48 s | Measured |
| TimescaleDB image on ARM64 | Proof of concept | Passed (Plan A), `ghcr.io/ncharles11/cnpg-timescaledb:18.7-ts2.32.2` | Passed |
| Push to production (AC-3) | n/a | About 9.5 min | Measured |
| R-10, Barman Cloud against OCI S3 | Compatibility | Closed | Closed |
| Network isolation (AC-1, `tests/netpol.sh`) | Allowed and blocked flows as designed | 26 passed, 0 failed, 29 s (9 allowed, 17 blocked, including Lookout egress) | Passed, 2026-12-09 |
| Crash-loop alert to Discord (AC-6a) | < 5 min | About 4 min 24 s from pod creation to the Discord message | Passed, 2026-12-09 |
| Alert rule unit tests (AC-6b) | Pass in CI | Backup freshness and `NodeIdleReclamationRisk` tests green (`vmalert-tool` v1.156.0) | Passed |
| Zero-downtime rolling update | No errors under load | 400/400 HTTP 200 during a 44 s rolling restart under a ~5 req/s probe (before the fix: 3 × 502 and 1 timeout) | Measured, 2026-12-09 |
| LedgerCore Redis outage | Recovery without an API restart | Rate-limit headers back 4 s after Redis returned; Celery worker reconnected in about 2 min | Measured, 2026-12-09 |
| Memory, `monitoring` namespace | n/a | About 848 MiB used (requests 960 MiB, limits 2048 MiB) | Measured, 2026-12-09 |
| Memory, `logging` namespace | n/a | About 329 MiB used (requests 640 MiB, limits 1392 MiB) | Measured, 2026-12-09 |
| Node memory used (about 7.7 GiB per node) | n/a | Master 37-38 %, worker-1 17.6 %, worker-2 21.1 % before the temporary ballast; 38.5 %, 30.6 %, 33.7 % with it | Measured, 2026-12-09 |

## Known Limitations

- The SendGrid API key is not configured yet, so e-mails fail in the Celery worker.
- Redis is ephemeral: queued tasks are lost on restart.
- Node-loss failover is not measured yet. Planned: Phase 6.
- Lookout and AnomaCheck are not deployed yet. Planned: Phase 5.
- The full DR drill is not run yet. Planned: Phase 6.
- The workers run a temporary memory ballast (`idle-guard`) so that Oracle does not treat them as idle (R-18). It is removed once Phase 5 workloads keep the nodes busy without it.
- The `CNPGBackupStale` rule covers LedgerCore only. The Lookout rule arrives with `lookout-db` in Phase 5.
- Grafana has no public Ingress. It is reached with `kubectl port-forward` over Tailscale.
- The Discord end-to-end test of the 24 h freshness rule (threshold lowered to 5 min through Git) is not recorded as run. The CI unit tests and a real alert firing during enablement are recorded. Open point, see the architecture document.

## Project Status

| Phase | Scope | Status |
| :-- | :-- | :-- |
| 1 | Infrastructure and cluster bootstrap | Done |
| 2 | Database and backup validation (CloudNativePG, Object Storage, failover, DR restore) | Done |
| 3 | GitOps deployment flow and LedgerCore MVP | Done, MVP milestone reached on 2026-12-08 |
| 4 | Monitoring, logging, hardening and acceptance tests (AC-1, AC-6) | Done, 2026-12-09 (one optional alert tweak open) |
| 5 | Lookout and AnomaCheck | Planned |
| 6 | Node-loss failover and full DR drill | Planned |

## Running Tests

- **CI (`.github/workflows/validate.yml`)**: runs on every pull request and on push to `main`. It renders every Kustomize build and unit-tests two alert rules with `vmalert-tool`: the backup-freshness rule and the `NodeIdleReclamationRisk` rule.
- **Cluster checks (`tests/`)**: run against a live cluster with `kubectl` access. See [`tests/README.md`](tests/README.md) for how to run each one.
  - `tests/netpol.sh`: AC-1, network isolation (26 checks including Lookout egress, passed 2026-12-09)
  - `tests/worker-loss.sh`: AC-4, worker resilience (skeleton)
  - `tests/crashloop-pod.yaml`: AC-6(a), crash-loop alert (passed 2026-12-09)
- AC-2 (external scan) and AC-5 (DR drill) are in `drydock-infra`.

## Deployment

Deployment is continuous. A commit to `main` is applied by Argo CD within about 3 minutes. Do not apply manifests by hand: Argo CD self-heals drift.

## Contributing

1. Open a pull request against `main`.
2. Make sure the `validate` workflow passes.
3. Keep secrets encrypted with SOPS. Never commit plaintext credentials, keys, or `*.dec.yaml` files.
4. For a database change, do not enable pruning on a database Application.

## License

MIT. See [LICENSE](LICENSE).
