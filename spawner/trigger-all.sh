#!/usr/bin/env bash
# Fires a real PagerDuty incident for every scenario in demo/scenarios/, so
# one command starts the whole demo instead of six. Each incident still goes
# through spawner/trigger-incident.sh unchanged — this only loops over it.
#
# Usage: PAGERDUTY_SERVICE_ID=<id> spawner/trigger-all.sh
#
# Watch every scenario at once while the spawner works through them:
#   kubectl get pods -A -l demo-scenario=true -w
set -euo pipefail

: "${PAGERDUTY_SERVICE_ID:?set PAGERDUTY_SERVICE_ID to the PagerDuty service to file against}"
dir="$(cd "$(dirname "$0")" && pwd)"

scenarios=(demo-bad-config demo-disk-full demo-image-pull demo-oomkill demo-pending demo-readiness)

for scenario in "${scenarios[@]}"; do
  "$dir/trigger-incident.sh" "$scenario"
  sleep 2
done

echo "All ${#scenarios[@]} incidents filed. Watch them get fixed with:"
echo "  kubectl get pods -A -l demo-scenario=true -w"
