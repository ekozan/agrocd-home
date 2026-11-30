# Monitoring (VictoriaMetrics + Grafana)

Application ArgoCD `monitoring` (`infra/15-monitoring.yaml`), chart
`victoria-metrics-k8s-stack`, namespace `monitoring`.

| Composant | Rôle |
|-----------|------|
| VictoriaMetrics operator | gère les CR VMSingle / VMAgent / VMServiceScrape |
| VMSingle | stockage + requêtes PromQL/MetricsQL, rétention 30 j, PVC Longhorn 10 Gi |
| vmagent | scrape toutes les 30 s |
| node-exporter | CPU, RAM, disque, réseau de chaque nœud |
| kube-state-metrics | état des objets Kubernetes |
| kubelet / cAdvisor | conso CPU / RAM par pod et conteneur |
| Grafana | https://grafana.ffd.link (LAN + NetBird), dashboards par défaut |

Pas d'Alertmanager, de vmalert ni de règles d'alerte. Pour en ajouter :
`alertmanager.enabled`, `vmalert.enabled`, `defaultRules.enabled`.

## Avant la première sync

1. Dépôt Helm ajouté à `appproject.yaml` → `kubectl apply -f appproject.yaml`.
2. OpenBao : `kv/kubernetes/monitoring/grafana` avec `admin_user` et
   `admin_password`.
3. DNS : `grafana.ffd.link` couvert par le split DNS `*.ffd.link` → Traefik.

## Vérifier

```bash
kubectl -n monitoring get pods,vmsingle,vmagent
kubectl top nodes
```

Grafana → Dashboards : « Node Exporter Full » / « Kubernetes / Views / Global »
pour la charge du nœud (CPU, load average, RAM) — utile pour juger un upgrade
de CPU.
