# Connect PagerDuty to Teleport

PagerDuty hosts its own [Model Context Protocol](https://modelcontextprotocol.io/)
(MCP) server. [Connecting it through Teleport](https://www.beams.run/docs/mcp/oauth/) means
every call made against PagerDuty — reading an incident, creating one — gets the same
audit trail and role-based access control as every other tool call in this repo, instead
of a bare API key living outside Teleport's view.

Two separate PagerDuty apps, not one: PagerDuty fixes a Classic OAuth app's scope at
registration — Teleport's roles can narrow what a connection does, but never grant more
than the PagerDuty app itself was given, so a read-only app and a read/write app are
required. Three connections use those two apps: the spawner connects to the read-only
app (to investigate incidents, carried into every Beam it creates) and to the
read/write app (so a Beam can leave a confirmation note once its fix lands); you
connect to the read/write app too, under your own identity, to fire demo incidents.

## Prerequisites

- A Teleport 19 cluster with `tsh` and `tctl` signed in.
- A PagerDuty account, with a user who has the Manager, Global Admin, or Account Owner
  base role. PagerDuty's OAuth app registration is UI-only — there's no REST API for
  this step, so it can't be scripted.
- The quickstart's kind cluster already running (step 3 of the main
  [README](../README.md)) — its Application Service agent is what serves both
  PagerDuty connections too.

## 1. Register two OAuth apps in PagerDuty

Repeat these steps twice — once for each connection:

- **Integrations → Developer Tools → App Registration → My Apps → New App.**
- Give it a name and description (for example, "Teleport read-only" and
  "Teleport trigger").
- Open the app, go to **Functionality**, add OAuth functionality, and choose
  **Classic User OAuth**. (The other option on this screen, Scoped OAuth, looks more
  precise but doesn't work yet against PagerDuty's MCP server — see
  [Troubleshooting](#troubleshooting).)
- **Permission Scope:** `Read` for the read-only app, `Read/Write` for the trigger app.
  This can't be changed after creation.
- **Redirect URL:** `http://127.0.0.1:3118/callback` for the read-only app,
  `http://127.0.0.1:3119/callback` for the trigger app — exactly these. PagerDuty
  requires `127.0.0.1`, not `localhost`, and each port matches what
  `teleport/pagerduty.yaml` already expects for that app.
- **Save.** Copy each app's **Client ID** and **secret** — the secret is shown once.

## 2. Create the Teleport resources

Edit `teleport/pagerduty.yaml`, replacing `REPLACE_WITH_YOUR_READONLY_CLIENT_ID` and
`REPLACE_WITH_YOUR_READWRITE_CLIENT_ID` with the two Client IDs from step 1, then apply
it:

```bash
tctl create -f teleport/pagerduty.yaml
```

This creates both apps (`pagerduty`, `pagerduty-trigger`) and the two roles that
control them: `pagerduty-mcp-readonly` (read-only, `teleport/spawner.yaml` already
delegates it to the spawner and every Beam it creates) and `pagerduty-mcp-trigger`
(read/write, delegated the same way, plus held by whoever runs
`trigger-incident.sh`).

## 3. Connect the read-only app, once

```bash
tsh mcp login pagerduty --identity=~/.tbot/on-call-spawner/identity \
  --proxy=$PROXY --client-secret --callback-port=3118
```

A browser opens once for you to approve PagerDuty's consent screen, and `tsh` asks for
the read-only app's client secret from step 1. This has to run under the spawner's own
identity, not yours — that's what lets the credential it stores carry forward into
every Beam the spawner creates from here on, with no further browser or human
involved, ever again.

Teleport keeps this working on its own after that: it refreshes the access token
automatically about every two weeks, and PagerDuty's refresh token only goes stale
after 210 days of no activity — the spawner's own polling keeps it well inside that
window.

## 4. Connect the trigger app as the spawner too

So that a Beam can leave a confirmation note on the incident it was given once its fix
lands. This is a second, independent connection to the same app from step 1 — PagerDuty
treats it as a separate grant from the one you make as yourself in step 5, each with its
own stored token:

```bash
tsh mcp login pagerduty-trigger --identity=~/.tbot/on-call-spawner/identity \
  --proxy=$PROXY --client-secret --callback-port=3119
```

Same client secret as step 1's trigger app, same one-time browser consent — this time
approved under the spawner's identity, so it carries into every Beam the spawner
creates, the same way step 3's read connection already does.

## 5. Connect the trigger app as yourself, once

Grant yourself `pagerduty-mcp-trigger` (keeping your existing roles), sign in again so
your certificate carries it, then connect:

```bash
me=$(tsh status --format=json | jq -r .active.username)
roles=$(tctl get "users/$me" --format=json | jq -r '.[0].spec.roles | join(",")')
tctl users update "$me" --set-roles="$roles,pagerduty-mcp-trigger"
tsh logout --proxy=$PROXY && tsh login --proxy=$PROXY

tsh mcp login pagerduty-trigger --client-secret --callback-port=3119
```

This one logs in as you, not the spawner — only whoever runs `trigger-incident.sh`
needs this connection.

## 6. Confirm it

```bash
tsh mcp ls --identity=~/.tbot/on-call-spawner/identity --proxy=$PROXY
tsh mcp ls
```

The first command should list both `pagerduty` (`Allowed Tools: [^browse_.*$]`) and
`pagerduty-trigger` (`Allowed Tools: [^manage_incidents$]`) — the spawner's two
connections from steps 3 and 4. The second should list `pagerduty-trigger` alone — your
own connection from step 5. Continue with the main [README](../README.md) to wire this
into the spawner's trigger.

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| Every call returns `403 {"error": "invalid_token", ...}`, even right after a clean browser consent | The app was registered as **Scoped OAuth** instead of Classic. Its tokens are valid — `api.pagerduty.com` accepts them — but `mcp.pagerduty.com` rejects them outright, a known, open PagerDuty issue ([pagerduty-mcp-server#169](https://github.com/PagerDuty/pagerduty-mcp-server/issues/169)). Re-register as Classic User OAuth. |
| `tools/list` returns `{"tools": []}`, with no error, even though `initialize` succeeded | A Teleport role gap: `mcp.tools` is a regex match against tool names, and an existing role (e.g. one written for a different MCP server) may not have a pattern matching PagerDuty's own tool names (`browse_*`/`manage_*`). Confirm the role in `teleport/pagerduty.yaml` is applied and held by the identity you're using. A `tsh login` that reuses an already-valid certificate won't pick up a newly added role — `tsh logout` first, then `tsh login` again. |
| `manage_incidents` returns a PagerDuty `403`, even though Teleport let the call through | The trigger app's Permission Scope is `Read`, not `Read/Write` — Teleport's role only controls which tool *names* are callable, not what the underlying PagerDuty token itself permits. Scope is fixed at registration; register a new trigger app with `Read/Write` instead. |
| The browser shows the **wrong** Client ID in PagerDuty's consent screen after you updated `teleport/pagerduty.yaml` | The Application Service agent serving this app can cache a stale copy of it. Restart that agent (for the quickstart's kind cluster: `helm upgrade --reuse-values teleport-sre-agent ...` or simply delete its pod) — `tsh mcp logout <app>` clears the stored *credential*, not the agent's cached app config. |
| `manage_incidents` (adding the confirmation note) intermittently fails inside a Beam when several Beams are running at once | A fresh MCP session to `mcp.pagerduty.com` occasionally comes up unauthenticated under concurrent load; a later attempt usually clears it. `spawner/apply-fix.sh` already retries this step a few times for exactly this reason — no action needed unless it fails every time. |

## Reference

| Thing | Value |
|---|---|
| MCP server URL (US) | `https://mcp.pagerduty.com/mcp` |
| Client type | Classic User OAuth (always issues a secret) |
| Read-only app's redirect URI | `http://127.0.0.1:3118/callback` |
| Trigger app's redirect URI | `http://127.0.0.1:3119/callback` |
| Tool naming | `browse_*` (read-only), `manage_*` (write) — one consolidated tool per resource, not one per verb |

Sources: PagerDuty's docs for [the MCP server](https://docs.pagerduty.com/ai-automation/advance/pagerduty-mcp-server),
[OAuth functionality](https://docs.pagerduty.com/developer/oauth-functionality), and
[app registration](https://docs.pagerduty.com/developer/register-an-app).
