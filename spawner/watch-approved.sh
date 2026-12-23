#!/usr/bin/env bash
# Watches for access requests a Beam this spawner created has filed, and
# applies each one the moment a person approves it — approving is the only
# action anyone takes in the whole loop from then on.
#
# Usage: TELEPORT_PROXY=<tenant> spawner/watch-approved.sh
#
# Reads the known-beams file spawner/poll-pagerduty.sh writes (each Beam's
# own identity alongside the short name needed to exec into it), and applies
# an approved request the same way spawner/apply-fix.sh does by hand, for
# the same reason: only the Beam's own creator can open a session into it.
# HolmesGPT still decides how to apply the fix — this script only notices
# the approval and starts that second investigation, in place of a person
# running apply-fix.sh themselves.
set -euo pipefail

export TELEPORT_PROXY="${TELEPORT_PROXY:?set TELEPORT_PROXY to your tenant, e.g. example.beams.run}"
export TELEPORT_IDENTITY_FILE="${TELEPORT_IDENTITY_FILE:-$HOME/.tbot/on-call-spawner/identity}"
interval="${WATCH_INTERVAL_SECONDS:-30}"

state_dir="$(dirname "$TELEPORT_IDENTITY_FILE")"
known_beams_file="$state_dir/known-beams"
applied_file="$state_dir/applied-requests"
# A request still being applied, so a later poll (apply-fix.sh runs two
# sequential HolmesGPT calls and can easily outlast one $interval) doesn't
# start a second, overlapping apply of the same request.
inflight_file="$state_dir/inflight-requests"
apply_fix="$(cd "$(dirname "$0")" && pwd)/apply-fix.sh"
touch "$known_beams_file" "$applied_file"
# Emptied, not just touched: it lives on the shared volume, which outlives
# this container restarting (an OOMKill, say) even though every backgrounded
# apply this process started did not. Nothing still "in flight" belongs to a
# process that no longer exists — leaving a stale entry here would block
# that request from ever being retried.
: > "$inflight_file"

echo "Watching for approved access requests every ${interval}s"
while true; do
  # A request's state is a number, not a word — 2 means Approved. Also
  # require the requester to be a Beam (bot-beam-<uuid>), so a person's own
  # approved requests are never touched.
  approved=$(tsh request ls --format=json 2>/dev/null \
    | jq -r '.[] | select(.spec.state == 2) | select(.spec.user | startswith("bot-beam-")) | (.spec.user + "," + .metadata.name)' 2>/dev/null || true)

  for entry in $approved; do
    requester="${entry%%,*}"
    request_id="${entry#*,}"
    grep -qx "$request_id" "$applied_file" && continue
    grep -qx "$request_id" "$inflight_file" && continue

    uuid="${requester#bot-beam-}"
    beam_id=$(awk -v u="$uuid" '$1 == u { print $2; exit }' "$known_beams_file")
    if [ -z "$beam_id" ]; then
      continue   # not a Beam this spawner created — leave it alone
    fi

    echo "$request_id" >> "$inflight_file"
    echo "Request $request_id approved for Beam $beam_id — applying the fix"
    # Backgrounded so several requests approved close together (all six
    # demo scenarios at once, say) apply in parallel instead of one at a
    # time — the same reason poll-pagerduty.sh backgrounds its own
    # tsh beams exec.
    (
      if TELEPORT_PROXY="$TELEPORT_PROXY" TELEPORT_IDENTITY_FILE="$TELEPORT_IDENTITY_FILE" \
           "$apply_fix" "$beam_id" "$request_id"; then
        echo "$request_id" >> "$applied_file"
      else
        echo "apply-fix.sh failed for request $request_id — will retry next poll" >&2
      fi
      sed -i.bak "/^$request_id\$/d" "$inflight_file" && rm -f "$inflight_file.bak"
    ) &
  done

  tail -n 500 "$applied_file" > "$applied_file.tmp" && mv "$applied_file.tmp" "$applied_file"
  sleep "$interval"
done
