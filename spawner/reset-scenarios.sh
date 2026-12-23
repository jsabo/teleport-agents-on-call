#!/usr/bin/env bash
# Breaks all six demo/scenarios/ workloads again, to start the demo over.
# Re-applying each manifest reverts anything HolmesGPT changed (an emptyDir
# sizeLimit, an image tag, a readiness probe port, ...) back to its original,
# broken value — the same command the README uses to break them the first
# time.
#
# Usage: spawner/reset-scenarios.sh
set -euo pipefail

dir="$(cd "$(dirname "$0")/.." && pwd)"
kubectl apply -f "$dir/demo/scenarios/"

echo "Reset. Watch them break again with:"
echo "  kubectl get pods -A -l demo-scenario=true -w"
