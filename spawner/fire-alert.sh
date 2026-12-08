#!/usr/bin/env bash
# The stand-in trigger until a real one (PagerDuty, AWS Security Hub) exists.
# Usage: TELEPORT_PROXY=<tenant> fire-alert.sh <demo-namespace, e.g. demo-disk-full>
#
# Creates one Beam from the on-call-agent phase and starts the investigation
# in it. Needs the spawner's tbot running with its identity file fresh
# (spawner/tbot.yaml); point TELEPORT_IDENTITY_FILE at it before running
# this, or edit the default below.
#
# TELEPORT_PROXY must also be set: `tsh --identity` alone isn't enough to
# pick a cluster — tsh fails with "tsh --identity also requires --proxy"
# without it (tool/tsh/common/tsh.go:1795). `tsh beams exec`'s shell isn't a
# login shell, so /etc/profile.d/holmesgpt.sh (the TOOL_MEMORY_LIMIT_MB fix,
# agent/holmesgpt.sh) never runs there either — exported explicitly below.
set -euo pipefail

scenario="${1:?usage: TELEPORT_PROXY=<tenant> fire-alert.sh <demo-namespace, e.g. demo-disk-full>}"
export TELEPORT_PROXY="${TELEPORT_PROXY:?set TELEPORT_PROXY to your tenant, e.g. example.beams.run}"
export TELEPORT_IDENTITY_FILE="${TELEPORT_IDENTITY_FILE:-$HOME/.tbot/on-call-spawner/identity}"

beam_id=$(tsh beams add --phase=on-call-agent --roles=sre-agent \
  --no-console --no-share-connected-accounts --format=json | jq -r .id)
echo "Beam $beam_id created for $scenario"

# tsh beams exec rejoins its command array with plain spaces before sending
# it over SSH, so any argument that needs to stay grouped (a quoted,
# multi-word script) gets flattened and misparsed on the Beam. The fix:
# keep every argument a single whitespace-free token. The payload below
# (including its own internal quoting) only gets parsed for the first time
# once bash reads it as a real script from stdin inside the Beam.
payload="export TOOL_MEMORY_LIMIT_MB=2048 && holmes ask -n --refresh-toolsets \"Find what is broken in namespace $scenario on cluster demo and file an access request for the fix.\""
encoded=$(printf '%s' "$payload" | base64 | tr -d '\n')

tsh beams exec "$beam_id" -- echo "$encoded" \| base64 -d \| bash
