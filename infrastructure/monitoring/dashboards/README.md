# Dashboards

Grafana dashboards as ConfigMaps labelled `grafana_dashboard: "1"`, picked up by
the Grafana sidecar in the `monitoring` namespace. Add them to
`../kustomization.yaml` when created (DR timings, CNPG, RAM budget per node).
