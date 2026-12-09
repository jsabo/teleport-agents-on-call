# Connect to PagerDuty's Remote MCP Server over OAuth

This is the setup for the PagerDuty spike: proving `tsh mcp login` can hold a
usable OAuth credential against PagerDuty's own MCP server before any of that
gets wired into the spawner or a Beam. Nothing here is wired into the spawner
yet — this is the prerequisite, not the feature.

PagerDuty hosts its own [Model Context Protocol](https://modelcontextprotocol.io/)
(MCP) server; there's nothing to install. The only thing to set up is an OAuth
2.1 client PagerDuty will hand a token to, and a Teleport role that lets a
user see PagerDuty's tools.

**Use Classic User OAuth, not Scoped OAuth.** PagerDuty's registration screen
offers both. Scoped OAuth looks like the right choice — it has a granular
per-resource scope picker — but as of December 2026 its tokens are rejected
outright by `mcp.pagerduty.com` (`403 invalid_token`), independent of client
confidentiality, account entitlement, or requested scope. See
[Troubleshooting](#troubleshooting) below.

**Register it as a confidential client (with a secret), not a public one.**
A non-confidential Classic OAuth client has no way to refresh its access
token — PagerDuty's own docs say the user must log in again every time the
30-day access token expires. A confidential client's token refreshes itself
indefinitely and unattended: Teleport renews it automatically, server-side,
roughly every 15 days, using PagerDuty's standard OAuth refresh grant
(no `tsh`, no browser, no human) — see
[Token lifetime and unattended operation](#token-lifetime-and-unattended-operation).

## What you do in PagerDuty (needs your own login — no API path for this part)

PagerDuty's OAuth app registration is UI-only; it isn't exposed over their REST
API, and it needs a user with the Manager, Global Admin, or Account Owner base
role. There's no way to script this part.

### 1. Create a throwaway Service

So spike traffic never touches anything real on the account:

- **Services → + New Service**. Name it something obvious, e.g.
  `teleport-agents-on-call-demo`. Any integration type is fine — this service
  only needs to exist and hold a test incident, not actually receive alerts.
- Note the service's ID (visible in its URL, `.../services/<ID>`) — hand it
  over once you have it.

### 2. Register the OAuth app as Classic User OAuth

- **Integrations → Developer Tools → App Registration** → **My Apps** → **New App**.
- Give it a name (e.g. `teleport-agents-on-call spike`) and a short description.
- Open the app, go to **Functionality**, add OAuth functionality, and choose
  **Classic User OAuth** (not Scoped OAuth — see the warning above).
- **Permission Scope: Read.** Classic OAuth has no granular per-resource
  picker; this is the broadest "read everything" grant, narrowed in practice
  by the Teleport role below, which only exposes the read-only `browse_*`
  tools regardless of what the PagerDuty token itself permits.
- **Redirect URL:** `http://127.0.0.1:3118/callback` — exactly this, nothing
  else. PagerDuty requires `127.0.0.1` (not `localhost`), and
  `tsh mcp login --callback-port 3118` listens on exactly that loopback
  address and path (confirmed from Teleport's own source,
  `tool/tsh/common/mcp_login.go`: the redirect URI it builds is always
  `http://<loopback>:<port>/callback`, no other path accepted).
- **Save.** Classic OAuth always issues a client secret — there is no
  non-confidential option for this client type. Copy both the Client ID and
  the secret; the secret is shown once.

### 3. Hand these back over

- The Client ID and secret
- The Service ID from step 1

## What I'll do once I have those

1. Create a Teleport `app` resource pointing at
   `mcp+https://mcp.pagerduty.com/mcp?tool_groups=full-tools` with
   `spec.mcp.oauth.mode: required`, `client_id` set to yours, and labeled so
   the existing `teleport-mcp-beams` agent picks it up.
2. Run `tsh mcp login pagerduty --client-secret` — this opens a browser once
   for you to approve the PagerDuty consent screen, then stores the resulting
   credential through Teleport's own external-credential store.
3. Create a Teleport role scoped to just this app, allowing only the
   `browse_*` tool names (PagerDuty's read-only tools), and add it to a test
   user. Without this, `tools/list` comes back empty — see
   [Troubleshooting](#troubleshooting).
4. Confirm a basic read call works (e.g. `browse_incidents` against the
   throwaway service) through that stored credential.

**Confirmed, same day: this works for the spawner and every Beam it creates, not just
an interactive human.** Run step 2 with `--identity=~/.tbot/on-call-spawner/identity`
instead of your own login — a browser still opens for you to click "Allow" once, but
the resulting credential files under the spawner bot's own identity
(`bot-on-call-spawner`), not yours. From then on, `tsh beams add` automatically carries
that credential into every Beam the spawner creates (Teleport's own credential-sync
mechanism, not anything built here) — no re-authentication inside the Beam, ever. The
only other thing needed: the bot resource itself (`tctl get bot/on-call-spawner`) and
`beam-spawner`'s own `delegation.roles` both need the PagerDuty role from step 3 added
alongside their existing roles, same as any other role grant.

## Token lifetime and unattended operation

Checked against PagerDuty's own docs (`docs.pagerduty.com/developer/oauth-functionality`,
"Token Lifetimes"), not tested live — this is a long-horizon policy question, not
something worth faking with a shortened TTL.

- Teleport refreshes the stored access token automatically, server-side, with no `tsh`
  command and no human, roughly every 15 days (half of PagerDuty's 30-day access token
  lifetime) — confirmed from source
  (`lib/auth/userexternalcredentials/userexternalcredentialsv1/mcp_oauth.go:375-428`).
  It correctly stores a rotated refresh token if one comes back, which PagerDuty's docs
  say it always does.
- PagerDuty's refresh token itself expires after 210 days of **no** refresh activity —
  irrelevant here, since the spawner's polling design refreshes far more often than
  that just by using the connection.
- PagerDuty's docs also describe a "rolling refresh window of 3 years" for a Classic
  User OAuth confidential client, and are ambiguous about whether that figure itself
  keeps extending with continued use, or is a fixed ceiling from the original consent.
  **Practically: this runs unattended indefinitely under normal operation.** The one
  honest open question is whether a human needs to click "Allow" again once every 3
  years if that figure turns out to be a hard cap — a world away from doing it per
  incident, and not worth designing around further without asking PagerDuty support.

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| Every call returns `403 {"error": "invalid_token", ...}`, even right after a clean browser consent | You registered a **Scoped OAuth** app. Its tokens are valid — `api.pagerduty.com` accepts them — but `mcp.pagerduty.com` rejects them outright. The token's `aud` claim never includes the MCP server's resource URL, regardless of the `resource=` parameter sent during the OAuth flow. This matches a known, still-open PagerDuty issue ([pagerduty-mcp-server#169](https://github.com/PagerDuty/pagerduty-mcp-server/issues/169)) about their Protected Resource Metadata and Authorization Server Metadata disagreeing on the token issuer. Re-register as Classic User OAuth instead. |
| `tools/list` returns `{"tools": []}`, with no error, even though `initialize` succeeded | Almost always a Teleport role gap, not a PagerDuty problem: Teleport's `mcp.tools` allow-list is a regex match against tool names, and it's easy to have an existing role (e.g. one written for a Kubernetes MCP server) whose patterns don't match PagerDuty's own tool names (`browse_*`/`manage_*`). Check which roles apply to this app via its labels, and confirm at least one has a pattern that matches, e.g. `mcp.tools: ["^browse_.*$"]`. A `tsh login` that reuses an already-valid certificate won't pick up a newly added role — `tsh logout` first, then `tsh login` again. |
| The browser shows the **old** app's Client ID in the PagerDuty consent screen after you registered a new app | The Application Service agent serving this app (`teleport-mcp-beams`) can cache a stale copy of the app resource. `tsh mcp logout <app>` clears the stored *credential*, not the agent's cached config — restart the agent instead. |

## Reference

| Thing | Value |
|---|---|
| MCP server URL (US) | `https://mcp.pagerduty.com/mcp` |
| Client type | Classic User OAuth (confidential; always issues a secret) |
| Redirect URI | `http://127.0.0.1:3118/callback` |
| Tool naming | `browse_*` (read-only), `manage_*` (write) — consolidated multi-action tools, not one tool per verb |

Sources: PagerDuty's own docs for [the MCP server](https://docs.pagerduty.com/ai-automation/advance/pagerduty-mcp-server), [OAuth functionality](https://docs.pagerduty.com/developer/oauth-functionality), and [app registration](https://docs.pagerduty.com/developer/register-an-app); [pagerduty-mcp-server#169](https://github.com/PagerDuty/pagerduty-mcp-server/issues/169) for the Scoped OAuth bug.
