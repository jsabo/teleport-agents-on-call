# Connect PagerDuty to Teleport

PagerDuty hosts its own [Model Context Protocol](https://modelcontextprotocol.io/)
(MCP) server. Connecting it through Teleport means every call a Beam makes against
PagerDuty — reading an incident, leaving a note — gets the same audit trail and
role-based access control as every other tool call in this repo, instead of a bare API
key living outside Teleport's view.

## Prerequisites

- A Teleport 19 cluster with `tsh` and `tctl` signed in.
- A PagerDuty account, with a user who has the Manager, Global Admin, or Account Owner
  base role. PagerDuty's OAuth app registration is UI-only — there's no REST API for
  this one step, so it can't be scripted.
- The quickstart's kind cluster already running (step 3 of the main
  [README](../README.md)) — its Application Service agent is what serves the
  PagerDuty connection too.

## 1. Register an OAuth app in PagerDuty

- **Integrations → Developer Tools → App Registration → My Apps → New App.**
- Give it a name and description.
- Open the app, go to **Functionality**, add OAuth functionality, and choose
  **Classic User OAuth**. (The other option on this screen, Scoped OAuth, looks more
  precise but doesn't work yet against PagerDuty's MCP server — see
  [Troubleshooting](#troubleshooting).)
- **Permission Scope: Read.**
- **Redirect URL:** `http://127.0.0.1:3118/callback` — exactly this. PagerDuty requires
  `127.0.0.1`, not `localhost`, and `tsh mcp login` listens on that exact loopback
  address and path.
- **Save.** Copy the **Client ID** and **secret** it shows you — the secret is shown
  once.

## 2. Create the Teleport resources

Edit `teleport/pagerduty.yaml`, replacing `REPLACE_WITH_YOUR_CLIENT_ID` with the Client
ID from step 1, then apply it:

```bash
tctl create -f teleport/pagerduty.yaml
```

This creates the `pagerduty` app, plus the two roles that control it: read-only access
to PagerDuty's tools (held by the spawner and every Beam it creates), and a separate
role, held only by whoever runs the demo, that can create incidents.

## 3. Connect it, once

```bash
tsh mcp login pagerduty --identity=~/.tbot/on-call-spawner/identity \
  --proxy=$PROXY --client-secret --callback-port=3118
```

A browser opens once for you to approve PagerDuty's consent screen, and `tsh` asks for
the client secret from step 1. This has to run under the spawner's own identity, not
yours — that's what lets the credential it stores carry forward into every Beam the
spawner creates from here on, with no further browser or human involved, ever again.

Teleport keeps this working on its own after that: it refreshes the access token
automatically about every two weeks
(`lib/auth/userexternalcredentials/userexternalcredentialsv1/mcp_oauth.go:375-428`),
and PagerDuty's refresh token only goes stale after 210 days of no activity — the
spawner's own polling keeps it well inside that window.

## 4. Confirm it

```bash
tsh mcp ls --identity=~/.tbot/on-call-spawner/identity --proxy=$PROXY
```

`pagerduty` should appear with `Allowed Tools: [^browse_.*$]`. Continue with the main
[README](../README.md) to wire this into the spawner's trigger.

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| Every call returns `403 {"error": "invalid_token", ...}`, even right after a clean browser consent | The app was registered as **Scoped OAuth** instead of Classic. Its tokens are valid — `api.pagerduty.com` accepts them — but `mcp.pagerduty.com` rejects them outright, a known, open PagerDuty issue ([pagerduty-mcp-server#169](https://github.com/PagerDuty/pagerduty-mcp-server/issues/169)). Re-register as Classic User OAuth. |
| `tools/list` returns `{"tools": []}`, with no error, even though `initialize` succeeded | A Teleport role gap: `mcp.tools` is a regex match against tool names, and an existing role (e.g. one written for a different MCP server) may not have a pattern matching PagerDuty's own tool names (`browse_*`/`manage_*`). Confirm the role in `teleport/pagerduty.yaml` is applied and held by the identity you're using. A `tsh login` that reuses an already-valid certificate won't pick up a newly added role — `tsh logout` first, then `tsh login` again. |
| The browser shows the **wrong** Client ID in PagerDuty's consent screen after you updated `teleport/pagerduty.yaml` | The Application Service agent serving this app can cache a stale copy of it. Restart that agent (for the quickstart's kind cluster: `helm upgrade --reuse-values teleport-sre-agent ...` or simply delete its pod) — `tsh mcp logout pagerduty` clears the stored *credential*, not the agent's cached app config. |

## Reference

| Thing | Value |
|---|---|
| MCP server URL (US) | `https://mcp.pagerduty.com/mcp` |
| Client type | Classic User OAuth (always issues a secret) |
| Redirect URI | `http://127.0.0.1:3118/callback` |
| Tool naming | `browse_*` (read-only), `manage_*` (write) — one consolidated tool per resource, not one per verb |

Sources: PagerDuty's docs for [the MCP server](https://docs.pagerduty.com/ai-automation/advance/pagerduty-mcp-server),
[OAuth functionality](https://docs.pagerduty.com/developer/oauth-functionality), and
[app registration](https://docs.pagerduty.com/developer/register-an-app).
