#!/bin/bash
set -ex

scriptdir=$(dirname "$0")

# secrets first: the HelmChart below is reconciled immediately and the Grafana pod wants the
# grafana-oidc Pocket ID Secret (envFromSecrets) and the admin Secret to exist
kubectl apply --namespace monitoring -f $scriptdir/secrets.yaml

# upgrade kube-prometheus-stack installations
kubectl apply -f $scriptdir/prometheus.yaml
kubectl apply -f $scriptdir/prometheus-lt.yaml

# alertmanager config
kubectl apply --namespace monitoring -f $scriptdir/alertmanagerconfig.yaml
# ingress
kubectl apply --namespace monitoring -f $scriptdir/ingress.yaml
# backup cronjob
kubectl apply --namespace monitoring -f $scriptdir/backup.yaml

# upload dashboards
kubectl apply --namespace monitoring -f  $scriptdir/grafana-dashboards