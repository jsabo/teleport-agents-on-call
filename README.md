# Respond to an alert with a fresh, disposable Teleport Beam — not a standing agent

A minimal bot — permitted to create a
[Teleport Beam](https://www.beams.run/docs/) (a short-lived sandbox VM with its own
identity) and to hand it read access, nothing more — turns one alert into one
investigation. [HolmesGPT](https://github.com/HolmesGPT/holmesgpt),
an open source SRE agent, runs inside that Beam, reads the cluster, and files a
[Teleport Access Request](https://www.beams.run/docs/identity/access-requests/) naming the
exact fix. A person approves it, the Beam makes that one change, and the Beam expires
on its own. The next alert gets its own new Beam, with its own identity — never a Beam
spawned from the last one, and the spawner itself is never a Beam either.

> Why not just let a Beam create its own successor? A chain of them is capped at 8 links,
> and a Beam's own lifetime is [about 11 hours](https://www.beams.run/docs/runtime/limits/) —
> self-renewal would top out around three days, not something you can leave running. A
> spawner that is never itself a Beam has no such ceiling: every Beam it creates starts
> its own fresh, independent identity.

**Related patterns.** If you'd rather hand the agent one incident by hand and watch it
work step by step, see
[teleport-sre-agents-beams](https://github.com/jsabo/teleport-sre-agents-beams): a
person starts a Beam and drives each step themselves. If you'd rather the agent check
continuously from inside your own Kubernetes cluster, with no Beams involved at all, see
[teleport-sre-agents-k8s](https://github.com/jsabo/teleport-sre-agents-k8s): a standing
bot checks on a schedule, and a person only approves the fix.

## What you'll see

1. You break a workload with `kubectl apply`, through Teleport: a container killed for
   using too much memory, a volume that fills up, a typo in a ConfigMap name.
2. You fire a stand-in alert (`fire-alert.sh`, until a real trigger such as PagerDuty or
   AWS Security Hub replaces it). The spawner creates a Beam and starts the investigation
   in it — nobody runs `tsh beams add` by hand.
3. The Beam reads the cluster through Teleport, works out the root cause, and files a
   Teleport Access Request naming the exact change.
4. You approve it in the Teleport Web UI.
5. The Beam makes that one change, and the workload is healthy again.
6. The Beam expires on its own. The audit log shows every tool call, the request, and who
   approved it — each tied to that one Beam's own identity, not to the spawner.

```mermaid
flowchart LR
  alert([Alert]) -- fire-alert.sh --> spawner
  subgraph spawnerhost [Standing process]
    spawner[Spawner bot<br/>never itself a Beam]
  end
  spawner -- tsh beams add --> tp[Teleport]
  tp -- creates --> beam
  subgraph beamvm [Teleport Beam, one per alert]
    holmes[HolmesGPT]
  end
  beam -.-> holmes
  holmes -- tsh mcp connect --> tp
  you([You]) -- approve --> tp
  tp -- tunnel opened from the cluster --> app
  subgraph k8s [Kubernetes cluster]
    app[Teleport Application Service] --> mcp[kubernetes-mcp-server]
    mcp -- the Beam's own Teleport token --> api[Kubernetes API and RBAC]
  end
```

## Quickstart: a demo cluster on your machine

The quickstart creates a local Kubernetes cluster named `demo` with
[kind](https://kind.sigs.k8s.io/), connects it to Teleport, and runs the spawner on your
machine. To use a cluster you already have, see [Use your own cluster](#use-your-own-cluster).

You need:

- A Teleport 19 cluster, for example a [Beams](https://www.beams.run/) tenant. `tsh` and
  `tctl` signed in (`tsh login --proxy=<your tenant>`) as a user who can create roles, apps,
  bots, join tokens and phases.
- Docker, [kind](https://kind.sigs.k8s.io/docs/user/quick-start/#installation), `kubectl`,
  Helm and `jq`.

### 1. Get the repository and set two variables

```bash
git clone https://github.com/jsabo/teleport-agents-on-call.git
cd teleport-agents-on-call
PROXY=<your tenant>      # for example example.beams.run
CLUSTER=demo
```

Run every command below from this directory, in this shell.

### 2. Create the roles and the spawner's identity

```bash
tctl create -f teleport/roles.yaml
tctl create -f teleport/spawner.yaml
tctl create -f demo/roles.yaml
```

| Role | Give it to |
|---|---|
| `beam-spawner` | only the bot `on-call-spawner` (step 2 does this) |
| `sre-agent` | the bot `on-call-spawner`, so it can delegate it to each Beam it creates (step 2) — not given to any human here |
| `sre-agent-write` | nobody: only an approved request grants it |
| `sre-agent-approver` | the people who approve changes |
| `sre-demo-operator` | the people who run the demo: break and watch the demo workloads through Teleport |

Add `sre-agent-approver` and `sre-demo-operator` to yourself. For a local user (password or
passkey), this keeps your other roles:

```bash
me=$(tsh status --format=json | jq -r .active.username)
roles=$(tctl get "users/$me" --format=json | jq -r '.[0].spec.roles | join(",")')
tctl users update "$me" --set-roles="$roles,sre-agent-approver,sre-demo-operator"
```

With SSO, map the roles in your identity provider instead. Then sign out and in again, so
your certificate carries the new roles:

```bash
tsh logout --proxy=$PROXY && tsh login --proxy=$PROXY
```

### 3. Create the demo cluster and connect it

```bash
sed "s/TELEPORT_PROXY/$PROXY/" demo/kind.yaml | kind create cluster --config=-
kubectl --context kind-demo apply -f demo/namespaces.yaml
helm upgrade --install sre-mcp cluster/sre-mcp --kube-context kind-demo \
  --namespace sre-mcp --create-namespace \
  --set cluster=$CLUSTER --set teleportProxy=$PROXY \
  -f demo/values.yaml
```

Run a Teleport agent in the cluster. It joins with a token that expires after 15 minutes
and opens a tunnel out to Teleport:

```bash
helm repo add teleport https://charts.releases.teleport.dev && helm repo update
token=$(tctl tokens add --type=kube,app --ttl=15m --format=text)
helm install teleport-sre-agent teleport/teleport-kube-agent --version 19.0.1 \
  --kube-context kind-demo --namespace teleport-sre-agent --create-namespace \
  --set 'roles=kube\,app' --set proxyAddr=$PROXY:443 --set authToken="$token" \
  --set kubeClusterName=$CLUSTER --set labels.sre-demo=enabled \
  --set "appResources[0].labels.mcp-cluster=$CLUSTER"
sed "s/KUBE_CLUSTER/$CLUSTER/g" cluster/mcp-app.yaml | tctl create
```

### 4. Start the spawner

Read back the one-time registration secret and render its `tbot` config:

```bash
secret=$(tctl get token/on-call-spawner --format=json | jq -r '.[0].status.bound_keypair.registration_secret')
mkdir -p ~/.tbot/on-call-spawner
sed -e "s/PROXY_HOST/$PROXY/" -e "s|TBOT_HOME_DIR|$HOME/.tbot/on-call-spawner|g" \
  spawner/tbot.yaml > ~/.tbot/on-call-spawner/tbot.yaml
```

In its own terminal, left running for the rest of this demo:

```bash
tbot start -c ~/.tbot/on-call-spawner/tbot.yaml --registration-secret="$secret"
```

Once it's joined, `tctl get token/on-call-spawner --format=json` shows an empty
`registration_secret` in another terminal — it's been consumed, and the keypair in
`~/.tbot/on-call-spawner/storage` is now the spawner's durable identity across restarts.

### 5. Build the Beam image

```bash
tsh phase apply -f beams/on-call-agent.yaml
```

This builds a [Beams phase](https://www.beams.run/docs/phases/getting-started/) in two
layers: `on-call-agent-tools` installs HolmesGPT on the default Beams image, and
`on-call-agent` adds `agent/`. It takes about 2½ minutes. `agent/clusters.yaml` already
lists the `demo` cluster.

## Demo scenarios

Each demo namespace holds one common failure. Any of them works for the demo:

| Namespace | What you see | Root cause | The fix the agent requests |
|---|---|---|---|
| `demo-oomkill` | CrashLoopBackOff, OOMKilled | the container needs 200 MiB, its limit is 128Mi | raise the memory limit |
| `demo-image-pull` | ImagePullBackOff | the image tag does not exist | set a valid tag |
| `demo-disk-full` | CrashLoopBackOff, "No space left on device" in the log | writes a 64 MiB index to a cache volume capped at 16Mi | raise the volume's `sizeLimit` |
| `demo-bad-config` | CreateContainerConfigError | refers to ConfigMap `app-confg`; the real one is `app-config` | correct the reference |
| `demo-readiness` | Running but 0/1 Ready; the Service has no endpoints | the readiness probe checks port 8080, nginx listens on 80 | point the probe at port 80 |
| `demo-pending` | Pending, FailedScheduling: Insufficient cpu | requests 64 CPUs | lower the CPU request |

## Run the demo

Keep three windows open:

| Window | What it shows |
|---|---|
| A terminal on your machine | the broken pods, then the fix landing |
| A shell watching the spawner | `fire-alert.sh` output, and the Beam it creates |
| The Teleport Web UI | the request to approve, then the Audit Log |

1. **Break the workloads.** With `kind`'s own admin context for the `demo` cluster,
   break all six and watch them all at once: every one carries the label
   `demo-scenario=true`.

   ```bash
   kubectl config use-context kind-demo
   kubectl apply -f demo/scenarios/
   kubectl get pods -A -l demo-scenario=true -w
   ```

   **Reset for the next run**, any time: `./spawner/reset-scenarios.sh` re-applies the
   same manifests, reverting whatever the agent changed back to broken.

   To watch through Teleport instead, as `sre-demo-operator`, go one namespace at a
   time — that role's access is scoped per namespace, not cluster-wide:

   ```bash
   tsh kube login demo
   kubectl -n demo-disk-full get pods -w
   ```

2. **Fire the alert.** In a second terminal, with the spawner's `tbot` still running,
   set `PROXY` again (it's a new shell) and export it as `TELEPORT_PROXY` — `tsh`
   needs it to pick a cluster when using an identity file; without it, `tsh` fails
   with "tsh --identity also requires --proxy":

   ```bash
   export TELEPORT_PROXY=<your tenant>
   ./spawner/fire-alert.sh demo-disk-full
   ```

   This prints the new Beam's ID and streams the investigation to this same terminal —
   `fire-alert.sh` runs it in the foreground, so there's nothing separate to attach to.

   HolmesGPT reads the cluster, works out the root cause, files one access request listing
   the exact change, and stops. It ends with the request ID, when it expires, the reason,
   and the two lines for the next step:

   ```text
   Fix filed as Teleport access request:

    • Request ID: <request ID>
    • Access Expires: Fri, 04 Dec 2026 13:54:36 UTC
    • Reason: increase spec.template.spec.volumes[name=cache].emptyDir.sizeLimit on
      Deployment demo-disk-full/search from 16Mi to 128Mi

   Once approved, run:

    tsh request show <request ID> > request.txt
    tsh login --request-id=<request ID>
   ```

3. **Approve.** In the Web UI, open Access Requests, read the reason, and approve it. Or:

   ```bash
   tsh request review --approve --reason="<why>" <request ID>
   ```

   The request expires after the time set in `sre-agent`'s `request.max_duration`
   (`teleport/roles.yaml`), 5 minutes by default — approved or not.

4. **Apply.** Teleport gates SSH access to a Beam by delegation-chain ownership, not by
   role grants — only the spawner that created the Beam can open a session into it, so
   the apply step runs through the spawner too, not a human `tsh beams ssh`:

   ```bash
   export TELEPORT_PROXY=<your tenant>
   ./spawner/apply-fix.sh <beam-id> <request ID>
   ```

   Your first terminal shows the new pod start and turn Ready.

## Where to see what happened

| What | Where |
|---|---|
| Every tool call, its arguments, and whether it was allowed | Web UI: Audit Log, MCP events — tied to that Beam's own `bot-beam-<id>`, never the spawner |
| Each request, its reason, and who reviewed it | Web UI: Access Requests, and the Audit Log |
| A summary of the session, with anything risky flagged | Web UI: Audit, Session Recordings ([Agentic Session Summaries](https://www.beams.run/docs/security/agentic-session-summaries/)) |
| Which Beam responded to which alert | `fire-alert.sh`'s own output, by timestamp against the Audit Log's `CreateBeam` event — Teleport doesn't yet let a caller attach a label at creation time, so this is a manual correlation, not a built-in field |
| Each Kubernetes API call the Beam makes | the cluster's API audit log, if enabled, as `teleport-oidc:bot-beam-<id>` |

## Go further

### Trigger it with a real PagerDuty incident

`fire-alert.sh` is a stand-in. This is the real thing: a standing poll loop watches
PagerDuty for newly triggered incidents and creates a Beam for each one, with no human
running anything by hand. Needs a PagerDuty account; see
[docs/pagerduty-oauth-setup.md](docs/pagerduty-oauth-setup.md) for the one-time setup,
then:

```bash
tctl create -f teleport/pagerduty.yaml
```

Start the poll loop, left running the same way as the spawner's `tbot`:

```bash
TELEPORT_PROXY=$PROXY PAGERDUTY_SERVICE_ID=<your service ID> ./spawner/poll-pagerduty.sh
```

Break a workload as usual, then fire a real incident instead of running `fire-alert.sh`:

```bash
PAGERDUTY_SERVICE_ID=<your service ID> ./spawner/trigger-incident.sh demo-disk-full
```

Or fire all six at once, to watch every scenario get fixed in one run:

```bash
PAGERDUTY_SERVICE_ID=<your service ID> ./spawner/trigger-all.sh
```

Within one poll interval, a Beam appears for each incident — same as before, but this
time it starts from the incident alone: it reads the incident through PagerDuty's own
tools to learn which namespace and cluster it concerns, then investigates and files the
request exactly as it already does today. Approve and apply the same way, or let
`watch-approved.sh` apply it for you — see [Run it unattended](#run-it-unattended) below.

Once the fix lands, the Beam leaves a confirmation note on the same incident, retrying
a few times since a fresh PagerDuty connection can occasionally come up unauthenticated
under concurrent load. This runs as a second, separate step in `spawner/apply-fix.sh`:
the approved request's own resource scoping hides every app but the one cluster it
named, so the Beam drops the request once the fix is verified and reconnects, this
time with PagerDuty visible. One caveat: PagerDuty's `manage_incidents` tool bundles
create, update and add_note into one name, so the Beam holding it could technically
call the other two as well — accepted as the cost of PagerDuty's own tool design.

### Run it unattended

So far, two things still need a person at a terminal: the spawner's own `tbot` has to
keep running somewhere, and applying an approved fix means running
`spawner/apply-fix.sh` by hand. `spawner/k8s/` removes both, as a Kubernetes Deployment
with no stored secret anywhere:

- **The spawner's identity comes from the pod itself**, not a secret you create and
  hand it. A `tbot` sidecar joins Teleport using the pod's own, kubelet-rotated
  `ServiceAccount` token (`join_method: kubernetes`) — the Auth Service verifies it
  against the cluster's own signing keys, pinned once into the join token. Restarting
  the pod just rejoins; there's nothing to renew or lose.
- **`watch-approved.sh` is the second standing process**, alongside `poll-pagerduty.sh`:
  it notices the moment a Beam's request is approved and runs `apply-fix.sh` itself.
  From here, approving is the only thing anyone does by hand.

Build the image (or use the one `.github/workflows/image.yaml` publishes to
`ghcr.io/<owner>/teleport-agents-on-call` on every push to `main`), point `kubectl` at
the cluster you want the spawner to run in, and:

```bash
spawner/k8s/make-token.sh | tctl create -f -
PROXY_ADDR=$PROXY:443 PAGERDUTY_SERVICE_ID=<your service ID> \
  IMAGE=ghcr.io/<owner>/teleport-agents-on-call:tsh-19.1.0 \
  spawner/k8s/render.sh | kubectl apply -f -
```

That's the whole install. `kubectl get secrets -n on-call-spawner` stays empty, now and
after every restart.

### Use your own cluster

The steps are the same as the quickstart, with four differences. You need admin `kubectl`
access and the ability to configure the cluster's API server.

1. **Name it.** Set `CLUSTER=<name>`, for example its name in `tsh kube ls`, and point
   `kubectl` at it.
2. **Make its API server trust Teleport** instead of quickstart step 3. Follow
   [docs/kubernetes-trust.md](docs/kubernetes-trust.md) for self-managed clusters, EKS, AKS
   or GKE.
3. **Choose the namespaces the agent may fix.** Create your namespaces and replace
   `-f demo/values.yaml` with `--set 'remediateNamespaces={payments,checkout}'`.
4. **Serve only the app.** Use your cluster's context instead of `kind-demo`, create the
   token with `--type=app`, and install the agent with `--set roles=app`, without
   `kubeClusterName` and `labels`.

Then add the cluster to `agent/clusters.yaml`: uncomment the example and put the cluster's
name in all three places. Re-run `tsh phase apply -f beams/on-call-agent.yaml`; Beams
created afterward can reach it.

If the spawner itself runs in this cluster (see [Run it unattended](#run-it-unattended)),
rebuilding the cluster rotates its signing keys: re-run `spawner/k8s/make-token.sh` and
recreate the token, or the pod's next join attempt fails.

### Other ways to extend

- **Approve from Slack or Teams:** add an
  [access request plugin](https://goteleport.com/docs/identity-governance/access-request-plugins/).
- **Stop one response mid-investigation:** `tctl lock --user=bot-beam-<id>` blocks that one
  Beam's identity everywhere, without touching the spawner or any other Beam.
- **Stop the spawner itself:** `tctl lock --user=bot-on-call-spawner` — no new Beams get
  created; Beams already running are unaffected. Works the same whether the spawner is a
  terminal `tbot` or the Kubernetes Deployment.
- **Model and cost:** `agent/model_list.yaml` sets the model, `claude-sonnet-5` through the
  Beams LLM Gateway.

## How it works

1. **The spawner holds only what it needs to create a Beam and hand it its roles.**
   Teleport can only ever [delegate](https://www.beams.run/docs/identity/delegation/) roles
   the caller already holds — there's no way to hand a Beam a role you don't have
   yourself. So the spawner's bot holds `beam-spawner` (create and read on kind `beam`,
   plus list and read on `access_request`, so it can notice an approval) and the three
   roles it delegates to each Beam: `sre-agent`, `pagerduty-mcp-readonly`,
   `pagerduty-mcp-trigger`. Holding those means the spawner *could* read clusters or
   PagerDuty directly, or file its own Access Request, the same as any other holder —
   but the spawner process itself only ever calls `tsh beams add`,
   `tsh mcp connect pagerduty` (read-only, to poll for incidents), and — once a Beam's
   request is approved — the same `apply-fix.sh` a person would otherwise run by hand.
   It could do more than it does; it just never does.
2. **Every alert gets its own Beam, with its own identity.** `fire-alert.sh` calls
   `tsh beams add --roles=sre-agent`, which creates a new Beam holding only the read-only
   `sre-agent` role. The spawner is never itself a Beam, so each one it creates is
   independent: locking, auditing, or revoking one has no effect on any other.
3. **One path to each cluster.** The Helm chart `cluster/sre-mcp` runs
   kubernetes-mcp-server in the cluster, and Teleport serves it as an
   [MCP app](https://www.beams.run/docs/mcp/k8s-clusters/), `sre-mcp-<cluster>`.
   HolmesGPT's own Kubernetes and shell tools are off; its only route to a cluster is
   `tsh mcp connect sre-mcp-<cluster>`.
4. **Writes need an approved request.** The Beam files an Access Request for the role
   `sre-agent-write` on one cluster's app, with every change in the reason. A person
   approves or denies it. An approval lasts at most 5 minutes (`sre-agent`'s
   `request.max_duration` in `teleport/roles.yaml`).
5. **Every call runs as the Beam, not the spawner.** Teleport adds a token for the caller
   to each request, valid for at most 10 minutes. The Kubernetes API sees
   `teleport-oidc:bot-beam-<id>` in the groups `teleport-oidc:<role>` — never the spawner's
   own identity.

| Who | Can read | Can change |
|---|---|---|
| The spawner | holds the grant to, but by design never calls `tsh mcp connect` or `tsh request create` itself | creates Beams, nothing else it actually does |
| A Beam it creates | workloads, events and logs in every connected cluster, not Secrets | nothing |
| The same Beam with an approved `sre-agent-write` | the same | workloads in the listed namespaces of one cluster, for up to 5 minutes |

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `fire-alert.sh` fails with `tsh --identity also requires --proxy` | `TELEPORT_PROXY` isn't set in this terminal — see step 2 of [Run the demo](#run-the-demo). |
| `fire-alert.sh` fails with a permission error | the spawner's `tbot` isn't running, or its identity file at `~/.tbot/on-call-spawner/identity` is stale. Check the `tbot` process and its log. |
| A `tsh` command inside a Beam exits with a Go out-of-memory crash | `tsh beams exec` skips the login-shell step that raises HolmesGPT's memory cap — see the inline export in `fire-alert.sh` and `spawner/apply-fix.sh` before changing either. |
| Your own `tsh beams ssh`/`exec` into a Beam fails with `ssh: unable to authenticate` | Teleport gates Beam SSH access by delegation-chain ownership, not by role grants — only the spawner that created the Beam can connect, even with `beam_labels`/`node_labels: {'*': '*'}` on your own role. Run the command as the spawner instead (`TELEPORT_IDENTITY_FILE=~/.tbot/on-call-spawner/identity tsh beams exec ...`), the same way `spawner/apply-fix.sh` does. |
| `tctl get token/on-call-spawner` still shows a `registration_secret` after step 4 | `tbot` hasn't joined yet. Check it's pointed at the right proxy and the token name matches. |
| `invalid access request "<id>"` from `tsh login --request-id` | the request expired — 5 minutes after it was created, by default. Fire the alert again. |
| HolmesGPT says the write tools are missing | the request isn't approved yet, or the apply step was skipped. Check with the reviewer. |
| A tool call fails with 401 | the API server doesn't accept the token: check the API server trust, and that the Application Service is v19. |
| A tool call fails with 403 naming `teleport-oidc:bot-beam-<id>` | Kubernetes RBAC refused it: a namespace not in `remediateNamespaces`, or a Secret. |
| Your own `kubectl` returns Forbidden | `sre-demo-operator` reaches only the `demo-*` namespaces, one at a time — a label selector doesn't change that, since Kubernetes RBAC scopes on the resource, not the selector. Use `kubectl config use-context kind-demo` for a cross-namespace view instead. |
| `tctl` rejects a field, or a command returns nothing it should | a client/server version mismatch — set `TELEPORT_TOOLS_VERSION=<version>` (from `tsh status`) and retry. |
| `tsh beams add` fails with `cannot relogin in non-interactive session` / `limit exceeded; please try again later` | the real cause is the second line — a capacity limit on Beam creation, not an authentication problem. `poll-pagerduty.sh` already retries on its own next poll. If it persists, capacity may be exhausted in the phase's current region: rebuild it elsewhere with `tsh phase rm on-call-agent`, `tsh phase rm on-call-agent-tools`, then `tsh phase apply --region=<region> -f beams/on-call-agent.yaml`. |
| `tsh beams ls --all` shows nothing even though Beams clearly exist | Beam visibility is gated by a delegation-chain expression on the Beam's own labels (its owner, a delegator, or a matching phase-owner trait) — not a flat role grant, so even `cluster-admin` can't see a bot's Beams this way. Add the preset role `beam-admin` to your own user (and sign out and in again) to see and manage every Beam regardless of who created it. |
| A session gets flagged by the `teleport-agent-secrets-exposed` classifier for "passing an AWS secret access key" | Classifiers are LLM judges, not regexes — a long hex or UUID string (another request's ID, a beam ID) quoted in the agent's own free-text reasoning can be misread as key material. The skill already avoids repeating other IDs in the request reason; if you see this, it's very likely a false positive. |

## Uninstall

```bash
pkill -f 'tbot start -c .*on-call-spawner'
pkill -f 'poll-pagerduty.sh'
pkill -f 'watch-approved.sh'
kubectl delete namespace on-call-spawner --context kind-demo   # if you ran it unattended
tctl rm bot/on-call-spawner
tctl rm token/on-call-spawner
tctl rm token/on-call-spawner-k8s   # if you ran it unattended
tsh phase rm on-call-agent
tsh phase rm on-call-agent-tools
helm uninstall teleport-sre-agent -n teleport-sre-agent --kube-context kind-demo
tctl rm app/sre-mcp-demo
tctl rm app/pagerduty
tctl rm app/pagerduty-trigger
kind delete cluster --name demo
tctl rm role/sre-agent-write
tctl rm role/sre-agent-approver
tctl rm role/sre-agent
tctl rm role/sre-demo-operator
tctl rm role/beam-spawner
tctl rm role/pagerduty-mcp-readonly
tctl rm role/pagerduty-mcp-trigger
rm -rf ~/.tbot/on-call-spawner
```

A role still on your own certificate can't be deleted cleanly — sign out and in again first
if `tctl rm role/...` fails on your own roles.

## Limits

- Teleport has no field for tagging a Beam with which alert triggered it at creation time.
  Correlating "which Beam responded to which alert" today means matching `fire-alert.sh`'s
  own log line against the Audit Log's `CreateBeam` event by timestamp.
- The write group may update and scale Deployments, StatefulSets and DaemonSets and delete
  Pods. It cannot read Secrets, change ConfigMaps or RBAC, or create anything. Edit
  `cluster/sre-mcp/templates/rbac.yaml` to allow more.
- `fire-alert.sh` is a stand-in for one incident at a time. It doesn't deduplicate: firing
  the same alert twice before the first Beam finishes creates two Beams investigating the
  same namespace.
- Beam creation is rate-limited. The limit isn't published and isn't configurable from
  this repo; firing many incidents in a short burst, especially while testing, can hit
  it — see [Troubleshooting](#troubleshooting).
- A Beam is [never reused](https://www.beams.run/docs/runtime/limits/). Every one expires
  and is torn down automatically about 11 hours after it's created, whether or not
  anything deletes it early — the spawner deletes each Beam as soon as it's done
  applying a fix, purely so `tsh beams ls --all` only shows Beams still doing
  something.

## Tested with

Teleport 19 (Beams) with `tsh`/`tctl`/`tbot` 19.1.0, HolmesGPT 0.49.0,
kubernetes-mcp-server v0.1.3, the `teleport-kube-agent` chart 19.0.1, `claude-sonnet-5`,
Helm 4.3.1, kind v0.33.0 (Kubernetes v1.37.0), and Docker on `linux/arm64` and
`linux/amd64` for the Kubernetes Deployment's image.

## Layout

| Path | Contents |
|---|---|
| `teleport/roles.yaml` | Roles `sre-agent`, `sre-agent-write`, `sre-agent-approver` |
| `teleport/spawner.yaml` | Role `beam-spawner`, the bot `on-call-spawner`, and its `bound_keypair` join token |
| `teleport/pagerduty.yaml` | The `pagerduty` and `pagerduty-trigger` apps, and the read-only and trigger roles that control them |
| `spawner/tbot.yaml` | The spawner's `tbot` configuration, for running it in a terminal |
| `spawner/fire-alert.sh` | The stand-in trigger: creates one Beam per alert and starts the investigation |
| `spawner/poll-pagerduty.sh` | The real trigger: watches PagerDuty and creates one Beam per incident |
| `spawner/trigger-incident.sh` | Fires a real PagerDuty incident, for `poll-pagerduty.sh` to pick up |
| `spawner/trigger-all.sh` | Fires a real PagerDuty incident for every `demo/scenarios/` workload at once |
| `spawner/reset-scenarios.sh` | Breaks all six demo workloads again, to start over |
| `spawner/apply-fix.sh` | Applies an approved access request inside the Beam that filed it, via the spawner, and deletes the Beam once it's done — only the Beam's own creator can open an SSH session into it |
| `spawner/watch-approved.sh` | Notices an approved request a Beam it created has filed, and runs `apply-fix.sh` itself — the piece that removes the last by-hand step in [Run it unattended](#run-it-unattended) |
| `image/Dockerfile` | The spawner's container image for [Run it unattended](#run-it-unattended): Teleport's `tsh`, copied from the official image, plus the scripts above |
| `.github/workflows/image.yaml` | Builds and pushes that image to `ghcr.io` on every push to `main` |
| `spawner/k8s/make-token.sh` | Prints a `kubernetes`-join token pinned to the signing keys of the cluster it will run in |
| `spawner/k8s/namespace.yaml`, `serviceaccount.yaml`, `configmap.yaml`, `deployment.yaml` | The spawner as a standing Kubernetes Deployment, with no stored secret |
| `spawner/k8s/render.sh` | Fills in the manifests above from environment variables and applies them — the one-command install |
| `beams/on-call-agent.yaml` | The Beams phase: HolmesGPT and `agent/` |
| `agent/clusters.yaml` | The clusters the agent can reach: one MCP server each |
| `agent/config.yaml` | HolmesGPT: the model, the skill, the shell allow-list, toolsets off |
| `agent/model_list.yaml` | The model, through the Beams LLM Gateway |
| `agent/skills/teleport-change-request/SKILL.md` | How the agent requests a change and applies an approved one |
| `agent/holmesgpt.sh` | Raises HolmesGPT's per-command memory cap so `tsh` can run |
| `cluster/sre-mcp/` | Helm chart: kubernetes-mcp-server and the Kubernetes RBAC for both groups |
| `cluster/mcp-app.yaml` | The Teleport MCP app for one cluster, with the token header |
| `cluster/apiserver/authentication-config.yaml` | API server configuration for self-managed clusters |
| `docs/kubernetes-trust.md` | Trusting Teleport's tokens on self-managed clusters, EKS, AKS and GKE |
| `docs/pagerduty-oauth-setup.md` | Connecting PagerDuty's MCP server to Teleport |
| `demo/kind.yaml` | The quickstart cluster, with its API server trusting Teleport |
| `demo/namespaces.yaml` | The six demo namespaces, each opened to the demo presenter's role |
| `demo/roles.yaml` | Role `sre-demo-operator`: break and watch the demo workloads through Teleport |
| `demo/scenarios/` | The six broken workloads, one file each, each labeled `demo-scenario=true` |
| `demo/values.yaml` | Chart values that open the demo namespaces to approved changes |
