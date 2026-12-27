#!/bin/bash
set -ex

scriptdir=$(dirname "$0")

kubectl apply -f $scriptdir/secrets.yaml
kubectl apply -k $scriptdir
