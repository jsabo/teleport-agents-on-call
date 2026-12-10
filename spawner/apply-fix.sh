#!/usr/bin/env bash
# Applies an approved access request inside the Beam that filed it.
#
# Usage: TELEPORT_PROXY=<tenant> spawner/apply-fix.sh <beam-id> <request-id>
#
# Needs the spawner's tbot still running (spawner/tbot.yaml). Teleport gates
# SSH access to a Beam by delegation-chain ownership, not by beam_labels/
# node_labels RBAC grants: a human's own identity gets "ssh: unable to
# authenticate" even holding beam_labels/node_labels/logins identical to
# beam-spawner's, while the spawner's own identity (the Beam's creator)
# connects immediately. So this runs as the spawner, the same identity
# fire-alert.sh and poll-pagerduty.sh already use to reach the Beam.
set -euo pipefail

beam_id="${1:?usage: TELEPORT_PROXY=<tenant> apply-fix.sh <beam-id> <request-id>}"
request_id="${2:?usage: TELEPORT_PROXY=<tenant> apply-fix.sh <beam-id> <request-id>}"
export TELEPORT_PROXY="${TELEPORT_PROXY:?set TELEPORT_PROXY to your tenant, e.g. example.beams.run}"
export TELEPORT_IDENTITY_FILE="${TELEPORT_IDENTITY_FILE:-$HOME/.tbot/on-call-spawner/identity}"

# Same whitespace-free, base64-encoded payload trick fire-alert.sh and
# poll-pagerduty.sh use: tsh beams exec rejoins its command array with plain
# spaces, so a multi-word script has to travel as one token.
payload="tsh request show $request_id > request.txt && tsh login --request-id=$request_id && export TOOL_MEMORY_LIMIT_MB=2048 && holmes ask -n --refresh-toolsets --file request.txt \"This access request was approved. Apply it.\""
encoded=$(printf '%s' "$payload" | base64 | tr -d '\n')

tsh beams exec "$beam_id" -- echo "$encoded" \| base64 -d \| bash
