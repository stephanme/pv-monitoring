#!/bin/bash
# install.sh - set up the pc02 graceful-shutdown hooks (see README.md).
#
# Prerequisite: .nodes/cluster/deploy.sh has been run once (RBAC + token Secret
# for the agent-node-cleanup ServiceAccount must exist in the cluster).
#
# Run from any machine with cluster access and ssh access to pc02 (plain user
# + sudo, no root login needed). It does NOT touch Home Assistant and does NOT
# restart k3s-agent on pc02 - the drop-in takes effect on the next stop/start
# of the unit.
#
#   ./install.sh                  # default: ssh pc02
#   PC02_SSH=user@host ./install.sh
#
# What it does:
#   1. build the token-only kubeconfig from the existing ServiceAccount token
#      (written next to this script, gitignored; the token itself is shared with
#      future temporary agents via the agent-node-cleanup ServiceAccount)
#   2. tar-stage scripts + drop-in + kubeconfig + install-remote.sh into a
#      private dir on pc02 (unprivileged ssh, no password needed)
#   3. run install-remote.sh there via ONE "ssh -t" sudo call (exactly one
#      password prompt - plain ssh has no tty and sudo refuses to authenticate)
#   4. remove the staging dir
set -ex
scriptdir=$(dirname "$0")
PC02_SSH="${PC02_SSH:-pc02}"
API_SERVER="https://k3s.fritz.box:6443"
KUBECONFIG_OUT="$scriptdir/agent-node-cleanup.kubeconfig"

# --- 1. build the node kubeconfig from the generated service-account token ---
# (RBAC itself is deployed once via ../cluster/deploy.sh; this only reads its token)
# keep the token out of the set -x trace: the trace prints EXPANDED test lines
# like [ -n "$token" ], so the whole token block must run with tracing off
# (the { } 2>/dev/null only silences the trace line of the set +/-x itself)
{ set +x; } 2>/dev/null
echo "reading agent-node-cleanup token from cluster..."
token=""
for _ in 1 2 3 4 5 6 7 8 9 10; do
  # Secret .data is base64-encoded by API contract -> decode (the {"\n"} spares
  # BSD base64 the missing trailing newline)
  token=$(kubectl -n kube-system get secret agent-node-cleanup-token -o 'jsonpath={.data.token}{"\n"}' 2>/dev/null | base64 -d || true)
  [ -n "$token" ] && break
  sleep 1
done
if [ -z "$token" ]; then
  echo "secret kube-system/agent-node-cleanup-token not found - run .nodes/cluster/deploy.sh first" >&2
  exit 1
fi

cafile=$(mktemp)
trap 'rm -f "$cafile"' EXIT
# kubectl decodes ConfigMap data on output, so ca.crt arrives as raw PEM - do NOT
# base64 -d it. The {"\n"} gives the file a trailing newline.
kubectl -n kube-system get configmap kube-root-ca.crt -o 'jsonpath={.data.ca\.crt}{"\n"}' > "$cafile"

rm -f "$KUBECONFIG_OUT"
kubectl --kubeconfig "$KUBECONFIG_OUT" config set-cluster k3s \
  --server="$API_SERVER" --certificate-authority="$cafile" --embed-certs=true
kubectl --kubeconfig "$KUBECONFIG_OUT" config set-credentials agent-node-cleanup \
  --token="$token"
kubectl --kubeconfig "$KUBECONFIG_OUT" config set-context agent-node-cleanup \
  --cluster=k3s --user=agent-node-cleanup
kubectl --kubeconfig "$KUBECONFIG_OUT" config use-context agent-node-cleanup
chmod 0600 "$KUBECONFIG_OUT"
{ set -x; } 2>/dev/null

# --- 2. stage files on pc02 as the (unprivileged) ssh user --------------------
# tar preserves modes: the kubeconfig keeps 0600, readable only by this user.
staging='$HOME/.pc02-install-staging'
tar -cf - -C "$scriptdir" \
  pc02-off-gate pc02-scale0 pc02-delnode install-remote.sh \
  k3s-agent.service.d/cleanup.conf agent-node-cleanup.kubeconfig |
  ssh "$PC02_SSH" "rm -rf $staging && mkdir -p $staging && tar -xf - -C $staging"

# --- 3. one sudo session (ssh -t => tty => exactly one password prompt) ------
# do the actual install as root: install-remote.sh installs everything with the
# right modes, daemon-reloads and smoke-tests; see the script for details.
ssh -t "$PC02_SSH" "sudo sh $staging/install-remote.sh $staging"

# --- 4. clean up staging -------------------------------------------------------
ssh "$PC02_SSH" "rm -rf $staging"
