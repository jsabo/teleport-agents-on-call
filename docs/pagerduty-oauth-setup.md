# Connect to PagerDuty's Remote MCP Server over OAuth

This is the setup for the PagerDuty spike: proving `tsh mcp login` can hold a
usable OAuth credential against PagerDuty's own MCP server before any of that
gets wired into the spawner or a Beam. Nothing here is built yet — this is the
prerequisite, not the feature.

PagerDuty hosts its own [Model Context Protocol](https://modelcontextprotocol.io/)
(MCP) server; there's nothing to install. The only thing to set up is an OAuth
2.1 client PagerDuty will hand a token to.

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

### 2. Register the OAuth app

- **Integrations → Developer Tools → App Registration** → **My Apps** → **New App**.
- Give it a name (e.g. `teleport-agents-on-call spike`) and a short description.
- Open the app, go to **Functionality**, add OAuth functionality, and choose
  **Scoped OAuth**.
- **Clear the "Confidential client" checkbox.** `tsh mcp login` is a CLI
  running PKCE — a public client, no secret to store. (This choice is
  permanent: "You cannot change the client type after you create the client.")
- **Scopes:** pick the minimal read-only scopes that cover incidents and
  services — nothing in `ai-agents` or any write scope. We only need the
  `incident-discovery` tool group for this spike (listing/triaging incidents),
  not `full-tools`. PagerDuty's docs don't enumerate exact Scoped-OAuth scope
  names outside their console, so pick whatever's named for incident/service
  read access when you're in the scope picker — flag me if it's ambiguous.
- **Redirect URL:** `http://127.0.0.1:3118/callback` — exactly this, nothing
  else. PagerDuty requires `127.0.0.1` (not `localhost`) for a client with no
  secret, and `tsh mcp login --callback-port 3118` listens on exactly that
  loopback address and path (confirmed from Teleport's own source,
  `tool/tsh/common/mcp_login.go`: the redirect URI it builds is always
  `http://<loopback>:<port>/callback`, no other path accepted).
- **Save.** Because it's a non-confidential client, the credentials screen
  shows only a **Client ID** — no secret. That's expected.

### 3. Hand these back over

- The Client ID
- The Service ID from step 1

## What I'll do once I have those

1. Run `tsh mcp login https://mcp.pagerduty.com/mcp?tool_groups=incident-discovery --client-id=<id> --callback-port=3118` from my own session — this opens a browser for you to approve the PagerDuty consent screen once, then stores the resulting credential through Teleport's own external-credential store.
2. Confirm a basic read call works (e.g. listing incidents on the throwaway service) through that stored credential.
3. Then — the actual point of the spike — check whether that same stored credential is usable by a **non-interactive** identity (the spawner bot, or a Beam), since that's unconfirmed and gates whether this design works at all.

## Reference

| Thing | Value |
|---|---|
| MCP server URL (US) | `https://mcp.pagerduty.com/mcp` |
| Tool group for this spike | `incident-discovery` — curated read-only triage tools |
| Tool groups to avoid for now | `ai-agents` (needs a write scope), `full-tools` (broader than we need) |
| Client type | Scoped OAuth, non-confidential (PKCE, no secret) |
| Redirect URI | `http://127.0.0.1:3118/callback` |

Sources: PagerDuty's own docs for [the MCP server](https://docs.pagerduty.com/ai-automation/advance/pagerduty-mcp-server), [OAuth functionality](https://docs.pagerduty.com/developer/oauth-functionality), and [app registration](https://docs.pagerduty.com/developer/register-an-app).
