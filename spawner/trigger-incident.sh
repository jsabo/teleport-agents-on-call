#!/usr/bin/env bash
# Fires a real alert: creates a PagerDuty incident, which spawner/
# poll-pagerduty.sh picks up and turns into a Beam — the real-trigger
# equivalent of fire-alert.sh. Run under your own tsh session, holding
# pagerduty-mcp-trigger (teleport/pagerduty.yaml); the spawner's own role
# is read-only and can't create incidents.
#
# Usage: PAGERDUTY_SERVICE_ID=<id> spawner/trigger-incident.sh <demo-namespace>
#
# The incident's own body names the namespace and cluster explicitly,
# because the Beam that investigates it has no other way to learn where to
# look — it starts from the incident, not from being told directly.
set -euo pipefail

scenario="${1:?usage: PAGERDUTY_SERVICE_ID=<id> trigger-incident.sh <demo-namespace, e.g. demo-disk-full>}"
service_id="${PAGERDUTY_SERVICE_ID:?set PAGERDUTY_SERVICE_ID to the PagerDuty service to file against}"
cluster="${CLUSTER:-demo}"

create_request=$(jq -nc --arg service_id "$service_id" --arg scenario "$scenario" --arg cluster "$cluster" '
  {jsonrpc:"2.0",id:1,method:"initialize",params:{protocolVersion:"2025-06-18",capabilities:{},clientInfo:{name:"trigger-incident",version:"1.0"}}},
  {jsonrpc:"2.0",id:2,method:"tools/call",params:{name:"manage_incidents",arguments:{request:{
    action:"create",
    incident:{
      title:("Investigate " + $scenario + " on cluster " + $cluster),
      service:{id:$service_id},
      urgency:"low",
      body:{details:("namespace=" + $scenario + " cluster=" + $cluster)}
    }
  }}}}
')

response=$(printf '%s\n' "$create_request" | timeout 20 tsh mcp connect pagerduty-trigger 2>/dev/null)
result=$(printf '%s' "$response" | jq -r 'select(.id==2)')

if printf '%s' "$result" | jq -e '.result.isError' >/dev/null 2>&1; then
  echo "Failed to create the incident:" >&2
  printf '%s' "$result" | jq -r '.result.content[0].text' >&2
  exit 1
fi

incident_id=$(printf '%s' "$result" | jq -r '.result.structuredContent.response.id // .result.structuredContent.id')
echo "Incident $incident_id created for $scenario on cluster $cluster"
echo "spawner/poll-pagerduty.sh will pick it up on its next poll."
