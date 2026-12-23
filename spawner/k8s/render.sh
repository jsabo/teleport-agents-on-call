#!/usr/bin/env bash
# Prints every manifest in this directory with its ${VAR} placeholders
# filled in, ready to pipe straight into kubectl — the one install command:
#
#   PROXY_ADDR=example.beams.run:443 PAGERDUTY_SERVICE_ID=PXXXXXX \
#     spawner/k8s/render.sh | kubectl apply -f -
#
# Run spawner/k8s/make-token.sh first and apply its output with tctl — the
# token it prints is what TOKEN_NAME below must match.
#
# PROXY_ADDR and PAGERDUTY_SERVICE_ID are required. Everything else has a
# default that matches make-token.sh and image/Dockerfile.
set -euo pipefail

: "${PROXY_ADDR:?set PROXY_ADDR to your tenant, e.g. example.beams.run:443}"
: "${PAGERDUTY_SERVICE_ID:?set PAGERDUTY_SERVICE_ID to the PagerDuty service to poll}"
TELEPORT_CLUSTER="${TELEPORT_CLUSTER:-${PROXY_ADDR%%:*}}"
TOKEN_NAME="${TOKEN_NAME:-on-call-spawner-k8s}"
TBOT_VERSION="${TBOT_VERSION:-19.1.0}"
IMAGE="${IMAGE:-ghcr.io/jsabo/teleport-agents-on-call:tsh-19.1.0}"

dir="$(cd "$(dirname "$0")" && pwd)"

render() {
  sed -e "s|\${PROXY_ADDR}|${PROXY_ADDR}|g" \
      -e "s|\${TELEPORT_CLUSTER}|${TELEPORT_CLUSTER}|g" \
      -e "s|\${TOKEN_NAME}|${TOKEN_NAME}|g" \
      -e "s|\${TBOT_VERSION}|${TBOT_VERSION}|g" \
      -e "s|\${IMAGE}|${IMAGE}|g" \
      -e "s|\${PAGERDUTY_SERVICE_ID}|${PAGERDUTY_SERVICE_ID}|g"
}

for f in namespace.yaml serviceaccount.yaml configmap.yaml deployment.yaml; do
  render < "$dir/$f"
  echo "---"
done
