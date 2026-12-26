#!/bin/bash
# deploy.sh - deploy the cluster-side RBAC for the agent-node cleanup hooks.
# Must be run once before a node's install.sh (pc02/install.sh assumes it exists).
set -ex
scriptdir=$(dirname "$0")
kubectl apply -f "$scriptdir/rbac.yaml"
