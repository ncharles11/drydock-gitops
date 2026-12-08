# drydock-gitops

Source of truth for the Drydock cluster, reconciled by ArgoCD (App of Apps).
See `docs/architecture.md` §5.5, §6, §8, §9 and §10 in the documentation repository.

| Path | Content |
| :-- | :-- |
| `bootstrap/` | ArgoCD Helm values (KSOPS, Application health Lua check) and the root Application, applied once by `drydock-infra/scripts/bootstrap-argocd.sh` |
| `clusters/prod/` | One Application per component, sync waves -1 to 4 |
| `infrastructure/` | Helm values and manifests: namespaces, cert-manager + issuers, CNPG, Barman Cloud Plugin, Traefik, monitoring (VMRules + unit test), logging |
| `apps/_components/` | `netpol-baseline`, `governance`, `issuer-prod`, `issuer-staging` |
| `apps/<app>/app` | Deployment, Service, Ingress, PDB; `overlays/prod` carries the image digest written by CI |
| `apps/<app>/db` | CNPG `Cluster`, `ObjectStore`, `ScheduledBackup`; `overlays/prod` and `overlays/dr` |
| `tests/` | AC-1, AC-4, AC-6 checks |

## Secrets

Every `*.enc.yaml` (and nothing else) holds a Secret. They are committed **as
placeholders** and must be filled and encrypted before the first push:

```bash
sops --encrypt --in-place path/to/file.enc.yaml
```

## DR switch (architecture §9.1, Decision Q-12)

One explicit commit: set the timestamped `serverName` in
`apps/<app>/db/overlays/dr/cluster-patch.yaml` and repoint
`clusters/prod/apps/<app>-db.yaml` from `overlays/prod` to `overlays/dr`.
