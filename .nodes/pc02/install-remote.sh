#!/bin/sh
# install-remote.sh - runs ON pc02 as root (via sudo from install.sh).
# $1 = staging directory (tar-extracted by install.sh, owned by the ssh user).
# All installs are overwrites -> safe to re-run.
set -e
stage="$1"

install -d -m 0755 /etc/systemd/system/k3s-agent.service.d /root/.kube /usr/local/bin

install -m 0755 \
  "$stage/pc02-off-gate" "$stage/pc02-scale0" "$stage/pc02-delnode" \
  /usr/local/bin/
install -m 0644 "$stage/k3s-agent.service.d/cleanup.conf" \
  /etc/systemd/system/k3s-agent.service.d/cleanup.conf
# root-only, mode 0600
install -m 0600 "$stage/agent-node-cleanup.kubeconfig" \
  /root/.kube/agent-node-cleanup.kubeconfig
# retire the legacy drain hook (the ExecStopPre directive never existed in
# systemd, so it has never run; harmless either way)
rm -f /usr/local/bin/pc02-drain

# agent nodes don't ship kubectl; hooks call /usr/local/bin/kubectl
if ! command -v kubectl >/dev/null 2>&1; then
  v=$(curl -fsSL https://dl.k8s.io/release/stable.txt)
  curl -fsSL "https://dl.k8s.io/release/$v/bin/linux/amd64/kubectl" -o "$stage/kubectl"
  install -m 0755 "$stage/kubectl" /usr/local/bin/kubectl
fi

# hooks apply at the next stop/start of the unit - no k3s-agent restart here
systemctl daemon-reload
systemctl show k3s-agent -p ExecStopPost -p TimeoutStopSec

# smoke test, non-fatal: node object can legitimately be absent
KUBECONFIG=/root/.kube/agent-node-cleanup.kubeconfig kubectl get node pc02 ||
  echo "WARN: smoke test failed - check: ssh pc02 'sudo KUBECONFIG=/root/.kube/agent-node-cleanup.kubeconfig kubectl get node pc02'"
