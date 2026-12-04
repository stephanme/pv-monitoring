#!/bin/bash
set -ex

scriptdir=$(dirname "$0")

kubectl apply -f $scriptdir/namespace.yaml
kubectl apply -f $scriptdir/ingress.yaml

$scriptdir/prometheus/deploy.sh
$scriptdir/modbus-exporter/deploy.sh
$scriptdir/fritzbox-exporter/deploy.sh
$scriptdir/blackbox-exporter/deploy.sh
