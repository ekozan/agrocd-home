# Monitoring (Prometheus + Grafana)

Application ArgoCD `monitoring` (`infra/15-monitoring.yaml`), chart
`kube-prometheus-stack`, namespace `monitoring`.

| Composant | Rôle |
|-----------|------|
| Prometheus operator | gère les CR Prometheus / ServiceMonitor / PrometheusRule |
| Prometheus | scrape toutes les 30 s, rétention 15 j (8 Go max), PVC Longhorn 10 Gi |
| node-exporter | CPU, RAM, disque, réseau de chaque nœud |
| kube-state-metrics | état des objets Kubernetes |
| kubelet / cAdvisor | conso CPU / RAM par pod et conteneur |
| Grafana | https://grafana.ffd.link (LAN + NetBird), dashboards par défaut |

Tous les `ServiceMonitor` / `PodMonitor` / `PrometheusRule` du cluster sont
pris en compte (pas de filtre sur le label `release`).

Règles par défaut actives (alertes visibles dans Grafana / l'UI Prometheus),
mais **pas d'Alertmanager** : aucune notification. Pour en recevoir :
`alertmanager.enabled: true` + config (mail, ntfy, Matrix…).

Désactivés (embarqués dans k3s/RKE2, pas de Service à scraper) : etcd,
scheduler, controller-manager, kube-proxy.

## Avant la première sync

1. Dépôt Helm ajouté à `appproject.yaml` → `kubectl apply -f appproject.yaml`.
2. OpenBao : `kv/kubernetes/monitoring/grafana` avec `admin_user` et
   `admin_password`.
3. DNS : `grafana.ffd.link` couvert par le split DNS `*.ffd.link` → Traefik.

## Vérifier

```bash
kubectl -n monitoring get pods,prometheus,servicemonitor
kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090   # UI Prometheus → Status > Targets
```

Grafana → Dashboards : « Node Exporter / Nodes » et « Kubernetes / Compute
Resources / Cluster » pour la charge du nœud (CPU, load average, RAM) — utile
pour juger un upgrade de CPU.
