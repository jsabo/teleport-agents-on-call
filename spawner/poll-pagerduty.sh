#!/usr/bin/env bash
# The real trigger: polls PagerDuty for newly triggered incidents on one
# service and creates a Beam per incident. No model call happens in this
# loop — it only reads PagerDuty (through the pagerduty-mcp-readonly role)
# and creates Beams; replaces running fire-alert.sh by hand.
#
# Usage: TELEPORT_PROXY=<tenant> PAGERDUTY_SERVICE_ID=<id> spawner/poll-pagerduty.sh
#
# Needs the spawner's tbot running with its identity file fresh
# (spawner/tbot.yaml), and the spawner bot holding pagerduty-mcp-readonly and
# pagerduty-mcp-trigger (teleport/spawner.yaml, teleport/pagerduty.yaml) — the
# second only so the Beam it creates can leave a note once its fix lands.
set -euo pipefail

service_id="${PAGERDUTY_SERVICE_ID:?set PAGERDUTY_SERVICE_ID to the PagerDuty service to watch}"
export TELEPORT_PROXY="${TELEPORT_PROXY:?set TELEPORT_PROXY to your tenant, e.g. example.beams.run}"
export TELEPORT_IDENTITY_FILE="${TELEPORT_IDENTITY_FILE:-$HOME/.tbot/on-call-spawner/identity}"
interval="${POLL_INTERVAL_SECONDS:-60}"

# Dedup is local, not PagerDuty-side: the spawner's role is read-only, so it
# can't acknowledge an incident to stop seeing it. A plain list of handled
# IDs, capped so the file never grows unbounded, is enough — PagerDuty
# already groups alerts into one incident before this ever sees it.
handled_file="$(dirname "$TELEPORT_IDENTITY_FILE")/pagerduty-handled-incidents"
touch "$handled_file"

# Every Beam's own Teleport username is bot-beam-<uuid>, not the short name
# this script uses to reach it — spawner/watch-approved.sh needs both, to
# match an access request's requester back to a Beam it can exec into. One
# line per Beam created, written here since this is the only place a
# uuid-to-name pair exists at the same time.
known_beams_file="$(dirname "$TELEPORT_IDENTITY_FILE")/known-beams"
touch "$known_beams_file"

list_request=$(jq -nc --arg service_id "$service_id" '
  {jsonrpc:"2.0",id:1,method:"initialize",params:{protocolVersion:"2025-06-18",capabilities:{},clientInfo:{name:"poll-pagerduty",version:"1.0"}}},
  {jsonrpc:"2.0",id:2,method:"tools/call",params:{name:"browse_incidents",arguments:{request:{action:"list",service_ids:[$service_id],statuses:["triggered"],limit:20}}}}
')

echo "Polling PagerDuty service $service_id every ${interval}s"
while true; do
  response=$(printf '%s\n' "$list_request" | timeout 20 tsh mcp connect pagerduty 2>/dev/null || true)
  incidents=$(printf '%s' "$response" \
    | jq -r 'select(.id==2) | .result.structuredContent.response[]? | .id' 2>/dev/null || true)

  for incident_id in $incidents; do
    if grep -qx "$incident_id" "$handled_file"; then
      continue
    fi
    echo "New incident $incident_id — creating a Beam"

    # Captured rather than let `set -e` kill the whole loop: a transient
    # failure here (a Beam-creation rate limit, a dropped connection) should
    # cost one retry next poll, not take down every incident in flight.
    #
    # stderr goes to its own file, not merged into stdout: a warning line on
    # an otherwise successful call would land ahead of the JSON and make
    # `jq` fail to parse it, misreporting a real success as a failure.
    # Not mktemp: it defaults to /tmp, read-only in the spawner's container.
    err_tmp="$(dirname "$TELEPORT_IDENTITY_FILE")/beam-add.err"
    beam_json=$(tsh beams add --phase=on-call-agent \
      --roles=sre-agent,pagerduty-mcp-readonly,pagerduty-mcp-trigger \
      --no-console --no-share-connected-accounts --format=json 2>"$err_tmp") || true
    beam_err=$(cat "$err_tmp")
    rm -f "$err_tmp"
    beam_id=$(printf '%s' "$beam_json" | jq -r '.id // empty' 2>/dev/null || true)
    if [ -z "$beam_id" ]; then
      echo "Failed to create a Beam for incident $incident_id, will retry next poll: ${beam_err:-$beam_json}" >&2
      continue
    fi
    beam_uuid=$(printf '%s' "$beam_json" | jq -r .uuid)
    echo "$beam_uuid $beam_id" >> "$known_beams_file"
    echo "Beam $beam_id created for incident $incident_id"

    # tsh beams exec rejoins its command array with plain spaces, so the
    # payload travels as one whitespace-free, base64-encoded token — same
    # fix fire-alert.sh uses for the same reason.
    payload="export TOOL_MEMORY_LIMIT_MB=2048 && holmes ask -n --refresh-toolsets \"A PagerDuty incident fired: $incident_id. Use the pagerduty tool's browse_incidents (action get) to read it, work out which Kubernetes namespace and cluster it concerns, then find what is broken there and file an access request for the fix.\""
    encoded=$(printf '%s' "$payload" | base64 | tr -d '\n')
    tsh beams exec "$beam_id" -- echo "$encoded" \| base64 -d \| bash &

    echo "$incident_id" >> "$handled_file"
  done

  tail -n 500 "$handled_file" > "$handled_file.tmp" && mv "$handled_file.tmp" "$handled_file"
  tail -n 500 "$known_beams_file" > "$known_beams_file.tmp" && mv "$known_beams_file.tmp" "$known_beams_file"
  sleep "$interval"
done
