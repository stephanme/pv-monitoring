#!/bin/bash
set -ex

scriptdir=$(dirname "$0")

kubectl apply -f $scriptdir/secrets.yaml
# --prune deletes stale hash-named configmaps from previous config.yaml edits;
# allowlisted to ConfigMaps so nothing else can be pruned accidentally.
kubectl apply --prune --prune-allowlist=core/v1/ConfigMap -l app.kubernetes.io/name=agentgateway -k $scriptdir
