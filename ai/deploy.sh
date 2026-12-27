#!/bin/bash
set -ex

scriptdir=$(dirname "$0")

kubectl apply -f $scriptdir/namespace.yaml

$scriptdir/agentgateway/deploy.sh
$scriptdir/open-terminal/deploy.sh
$scriptdir/open-webui/deploy.sh
$scriptdir/searxng/deploy.sh