# Hosted showcase

A publicly reachable demonstration of Hippocampus — the web console, OpenSearch content search
(keyword **and semantic**), and the Grafana/OTEL telemetry stack — with the UI protected by an
identity provider. What is hosted is **one combined stack** serving **five consoles**, each a store
with a different shape, behind a single Caddy, a single Keycloak and a single Grafana:

| Console                    | Shape                                                                         | Driven by                  |
| -------------------------- | ----------------------------------------------------------------------------- | -------------------------- |
| **book**                   | _Great Expectations_ reloaded daily, summarised, decaying                     | `hippocampus-gen-book`     |
| **bluesky**                | two curated feeds, reinforced by the likes and reposts they earn              | two Bluesky bridges        |
| **agent** / **agent-flat** | one writer, two stores — the twin is told every memory is equally significant | `hippocampus-gen-agent`    |
| **observer**               | an agent that reads the bluesky store and decides for itself what matters     | `hippocampus-gen-observer` |

The generators come from [`hippocampus-gen`](https://github.com/fastbean-au/hippocampus-gen) and run
**as containers in the stack**, so one `up -d` brings up the servers and the load that feeds them.
The service configs are `showcase/config.showcase-*.json`, one per console, and the stack is
[`showcase/compose.showcase-combined.yaml`](../showcase/compose.showcase-combined.yaml). This
document covers the identity-provider setup and how to run it; the per-cloud VM provisioning is a
separate runbook — [GCP](showcase-gcp.md) or [OCI](showcase-oci.md).

> **Single-console stacks still ship**, and the per-cloud runbooks are written against them: a
> **book** stack ([`…-book.yaml`](../showcase/compose.showcase-book.yaml)) and a **logs** stack
> ([`…-logs.yaml`](../showcase/compose.showcase-logs.yaml)), each with a Caddy and a Keycloak of its
> own. The logs console was retired from the hosted stack on 2026-08-27 — the agent pair came to show
> the same thing, significance deciding what survives, with a _control_ to compare it against, which
> the logs trickle never had. The stack, the config and the generator are all unchanged; only the
> hosted console is gone.

> **Tight on resources?** There is also a **lite** single stack that trades OpenSearch content search
> and the Grafana/OTEL telemetry for a footprint that fits a 0.25 vCPU / 1 GiB VM — see
> [A lite single stack](#a-lite-single-stack-e2-micro) below.

## What the configs assume

Every **console** config uses `auth.method: idp`, enables OpenSearch, and ships metrics/traces to
`otel-lgtm` (the [lite stack](#a-lite-single-stack-e2-micro) is the exception on the last two).
All of them **compress the decay clock** so forgetting, summarisation and capacity eviction play out
within a session rather than over real days — but each compresses it by a different amount, because
the five stores are fed at wildly different rates:

| Config                | `unitsOfAgeInDays` | one age unit | `deletionThreshold` | Capacity target          |
| --------------------- | ------------------ | ------------ | ------------------- | ------------------------ |
| **book**              | 0.002              | ~3 min       | 5                   | uncapped                 |
| **bluesky**           | 0.125              | 3 h          | 5                   | 850 KB / 1,600 memories  |
| **agent** and `-flat` | 0.000138888889     | 12 s         | **0**               | 160 MB                   |
| **observer**          | 0.02               | ~29 min      | 50                  | 8 MB                     |
| **logs** (retired)    | 0.002              | ~3 min       | 5                   | 200 MB / 50,000 memories |

They differ beyond the clock where the shapes differ:

- **book** enables summarisation (`summarisationMinMemories: 20`, `summarisationMinAgeInDays: 0`) and
  leaves capacity uncapped — the store is small and purged each day.
- **book** also enables **semantic search** (`llm.embedding`), so the console's search tab offers
  keyword, semantic, and hybrid modes. See [Semantic search](#semantic-search) below for why it
  rides with the book example and not the others.
- **bluesky** enables summarisation too, and is the only one that performs it **itself**
  (`llm.enabled` + `llm.autoSummarise`): the book example's summaries are written by its
  generator, which bluesky has no equivalent of. See
  [Auto-summarisation](#auto-summarisation-bluesky) below.
- **agent** and **agent-flat** set `deletionThreshold: 0`, which switches value-based consolidation
  off entirely and leaves the **capacity target as the only thing that forgets**. The pair is the one
  comparison here with a control, so see [the agent pair](#the-agent-pair--one-workload-two-stores);
  the two configs are byte-identical apart from their OpenSearch index name.
- **observer** is the only one with `callbacks.enabled`, POSTing what it forgets to a deliberately
  trivial receiver — see
  [the callback queue](#the-callback-queue--the-push-half-of-forgetting).
- **logs** disables summarisation and caps the store (`capacityBytes`/`capacityMemories`) so eviction
  keeps the ever-growing trickle bounded.

> **The LLM keys are `llm.*`, which the service has spoken since 0.43.0.** The old name was
> `ollama.*`, still honoured as a deprecated alias by the binary but no longer used here. This
> matters when a server is pinned or rolled back: the configs are bind-mounted from this checkout and
> read at container start, so `deploy-servers.sh --version 0.42.x` would leave the block **unread** —
> semantic search and auto-summarisation silently off, with nothing failing to say so. Roll the config
> back with the server, or stay on 0.43.0 or later.

## Semantic search

The stack runs an extra `ollama` service holding a small embedding model (and, for
[auto-summarisation](#auto-summarisation-bluesky), a small generation model). Hippocampus turns
each memory body into a vector through it and stores that in the OpenSearch k-NN index, so the
console's search tab can find a passage by **meaning** as well as by its words — searching the book
for "a sudden change in fortune" surfaces passages that never use those words. The console reads the
available modes from `WhoAmI` and shows a **Mode** picker (keyword / semantic / hybrid, defaulting
to hybrid) only where the deployment can serve more than one.

It is wired to the **book** service only, for two reasons that happen to agree:

- Semantic search is most worth demonstrating on prose, where paraphrase is the whole point. Log
  lines are terse and structured, and keyword search is genuinely the better tool for them.
- Embedding runs on the **write path**, so putting it in front of the logs generator's continuous
  trickle would spend the VM's shared CPU all day for the less interesting demo. The book generator
  writes in a burst once every 24 hours and is then quiet, which suits it far better.

The model is **`all-minilm`** (~45 MB, 384 dimensions) rather than the more usual
`nomic-embed-text` (~275 MB, 768) — a deliberate footprint choice for a demo VM already running
Postgres, OpenSearch, Keycloak and Grafana. Override it with `EMBEDDING_MODEL`, but note that
changing the model means changing `llm.embedding.dimensions` in the config to match **and**
rebuilding the index (`--backfill-search --reindex`): a k-NN index fixes its vector width at
creation.

The `ollama` service pulls its models on first start, and its healthcheck gates on **both being
present** rather than on the port being open — so `hippocampus` waits for it and no memory is
stored before it can be embedded. First boot therefore takes a minute or two longer than before,
and the models persist in a volume across restarts.

Two operational consequences worth knowing:

- The book config raises `opensearch.reconcileIntervalSeconds` to 3600. The reconciliation sweep
  re-embeds every memory it visits (it must, or it would replace documents with vectorless copies
  and silently strip them from semantic search), which makes it far more expensive than the plain
  re-index it used to be.
- A `--reset` book cycle re-embeds the whole book. That is the burst the sizing note accounts for.

## Auto-summarisation (bluesky)

Summarisation is two separate things, and the difference is why the book and bluesky examples are
wired differently.

The **candidate scan** only ever _identifies_ events worth condensing — enough memories
(`consolidation.summarisationMinMemories`), quiet for long enough
(`consolidation.summarisationMinAgeInDays`) — and publishes them on `GetSummarisationCandidates` for
the console's Candidates tab. It runs inside the sleep cycle, so it needs `consolidation.enabled`
(the default; a replica runs no sleep cycle and so never produces the list). The service does not
read memory bodies, so it cannot write the summary itself.

Something then has to **do** the summarising, by calling `ReplaceMemoriesWithSummary` with text it
authored. In the book example that is the generator (`cmd/book --summarize`). Bluesky has no
generator — the bridge is both loader and load, and it cannot summarise — so it uses the other
route: `llm.enabled` plus `llm.autoSummarise` make the sleep cycle summarise its own
candidates with the embedded LLM, right after the scan that found them. A visitor cannot stand in
for either, because `SummariseMemories` and `ReplaceMemoriesWithSummary` are both `TierWriter`
(`auth/authz.go`) and the demo login is a reader.

The summary is stored as one `is_summary` memory replacing every memory of the event, inheriting the
**highest significance among those it replaced** — so a condensed thread lives at least as long as
its headline did. Because the scan excludes `is_summary` rows, a summarised thread only reappears as
a candidate once fresh replies have accumulated again.

The tuning is all about not spending the box's CPU on it:

- `summarisationMaxCandidates: 3` bounds one cycle to three generations, and the scan orders by
  memory count descending, so the fattest threads go first. With `llm.timeoutSeconds: 45` the
  worst case stays inside the 180 s `sleep.periodSeconds` (cycles are serialised, so an overrun only
  delays the next one — but a cycle that never finishes on time is a cycle whose other passes are
  late too).
- `llm.maxMemories: 40` and `llm.promptCharLimit: 6000` keep the prompt inside a 0.5 B model's
  usefully-attended context; `temperature: 0.2` keeps the summary faithful rather than inventive.
- `summarisationMinAgeInDays` **must stay 0 here.** It is a whole-day integer, and under this
  config's clock (`unitsOfAgeInDays: 0.125`) an unengaged headline lives ~6 hours and a reply under
  two. Any value ≥ 1 asks for threads untouched for a day, which under this decay is a thread that
  has already been deleted — the candidate list would be permanently empty. The cost of 0 is that an
  active thread can be condensed mid-conversation; `summarisationMinMemories` is the only real
  brake, and 3 is deliberately eager so the demo visibly does something.

Failure is best-effort throughout: an unreachable model, a timeout, or an event that changed since
the scan is logged and skipped without failing the sleep cycle.

### The one issuer rule

`auth.issuer` (which the **service** uses to discover the JWKS and which it enforces against each
token's `iss`) and `auth.ui.issuer` (which the **browser** runs OIDC discovery against) **must be the
same canonical URL** — the one the identity provider stamps into `iss`. A split-horizon setup (the
browser using a public URL while the service dials an internal one) makes the `iss` claim mismatch
`auth.issuer` and every token is rejected. On a deployed VM this is the single public provider URL
that both the browser and the service containers reach. Override both per deployment:

```sh
HIPPOCAMPUS_AUTH_ISSUER=https://auth.example/realms/hippocampus
HIPPOCAMPUS_AUTH_UI_ISSUER=https://auth.example/realms/hippocampus
```

(All config keys are overridable as `HIPPOCAMPUS_<KEY>` with `.`→`_`.)

## Keycloak (self-hosted)

A ready-to-import realm lives at
[`showcase/keycloak/realm-hippocampus.json`](../showcase/keycloak/realm-hippocampus.json). It defines:

- realm roles `reader` / `writer` / `admin` (mapped straight onto Hippocampus's tiers);
- a **public SPA client** `hippocampus-console` (Authorisation Code + PKCE, no secret) for the `/ui`
  console — set its `redirectUris` to your console URLs (the file ships localhost plus one
  `https://<console>.hippocampus.example/ui` placeholder per console);
- a **confidential client** `hippocampus-gen` (client-credentials, `serviceAccountsEnabled`) with the
  `admin` role, for the generators, plus one `writer` client per Bluesky bridge
  (`hippocampus-bluesky-bridge`, `…-worldnews` — separate because the console's Deployment tab draws
  an inbound component per `client_id`, so one shared client would merge them into a single node) —
  **change every `secret`** before deploying;
- a single demo user `demo` (password `demo`) so visitors who sign in to a console can
  **browse but not mutate** — the showcase is read-only for people, and all writing is done by the
  `hippocampus-gen` service account. The `writer`/`admin` roles are still defined (the generator uses
  `admin`); add `writer-demo`/`admin-demo` users back if you want interactive write access.

Keycloak publishes roles under the nested `realm_access.roles` claim, which is why the configs set
`auth.roleClaim: "realm_access.roles"` (resolved via the dotted-path lookup — see
[Authorisation](https://github.com/fastbean-au/hippocampus/blob/main/docs/configuration.md#authorisation)). Keycloak's access token has no `aud` for these
clients, so `auth.audience` is left empty (unenforced).

**The realm defines no groups, so every token here is unscoped** — it sees the whole of whichever
store it is talking to. That is deliberate: the showcase demonstrates _forgetting_, and each console
already has a store to itself, so there is nothing within one for a partition to separate.
[Group scoping](https://github.com/fastbean-au/hippocampus/blob/main/docs/configuration.md#group-scoping)
is the feature you would reach for when several teams share **one** store, and it is worth knowing
two things before copying this realm into a deployment that does:

- A token carrying **no** `groups` claim is unscoped, which is the _most_ privileged shape a token
  has, not the least. Add Keycloak group memberships plus a `groups` protocol mapper, set
  `auth.groupsClaim` if you name it differently, and set `auth.requireGroupScope` so a token that
  arrives without one is refused rather than silently handed everything.
- `Sleep`, `Purge` and `PreviewConsolidation` act on the whole store and are refused to a scoped
  token whatever its tier, so a generator or operator that calls them needs an unscoped one. In this
  showcase `hippocampus-gen` uses `--reset` (a purge) and `--summarize` (which nudges `Sleep`), which
  is exactly that case.

Run it (dev mode, importing the realm):

```sh
podman run -d --name keycloak -p 8092:8080 \
  -e KEYCLOAK_ADMIN=admin -e KEYCLOAK_ADMIN_PASSWORD=admin -e KC_HOSTNAME_STRICT=false \
  -v "$PWD/showcase/keycloak/realm-hippocampus.json:/opt/keycloak/data/import/realm.json:ro,Z" \
  quay.io/keycloak/keycloak:26.0 start-dev --import-realm
```

Then point a stack at it (`issuer` = `http://localhost:8092/realms/hippocampus`). A machine token for
the generators:

```sh
curl -s -X POST http://localhost:8092/realms/hippocampus/protocol/openid-connect/token \
  -d grant_type=client_credentials -d client_id=hippocampus-gen \
  -d client_secret=<secret> | jq -r .access_token
```

or let the generator fetch it itself with `--oidc-issuer/--oidc-client-id/--oidc-client-secret` (see
the generator's [Authentication](https://github.com/fastbean-au/hippocampus-gen#authentication)).

## Auth0 (SaaS)

Auth0 is wired through the same `auth.method: idp` path; only the config values differ. In the Auth0
dashboard:

1. **APIs → Create API.** The **Identifier** you choose is the **audience**. Enable RS256. This is
   what makes Auth0 mint a _JWT_ access token — without an audience it returns an opaque token that
   cannot be verified.
2. **Applications → Create → Single Page Application** for the console. Add your console URL to
   _Allowed Callback URLs_ and _Allowed Web Origins_. PKCE is automatic for SPAs.
3. **Applications → Create → Machine to Machine**, authorise it for the API above, for the
   generators (client-credentials). Grant it the permission/role your `admin` tier maps to.
4. **Add roles to the token.** Auth0 does not put roles in a standard claim; add a Login/Client-
   Credentials **Action** that sets a namespaced claim, e.g.
   `api.accessToken.setCustomClaim("https://hippocampus.example/roles", ["admin"])` (or from the
   user's assigned roles). The namespace must be a URI Auth0 won't strip.

Then the config (via env overrides on the showcase config):

```sh
HIPPOCAMPUS_AUTH_ISSUER=https://YOUR_TENANT.us.auth0.com/
HIPPOCAMPUS_AUTH_UI_ISSUER=https://YOUR_TENANT.us.auth0.com/
HIPPOCAMPUS_AUTH_AUDIENCE=https://api.hippocampus.example        # the API Identifier
HIPPOCAMPUS_AUTH_UI_AUDIENCE=https://api.hippocampus.example     # so the browser gets a JWT
HIPPOCAMPUS_AUTH_UI_CLIENTID=<spa-client-id>
HIPPOCAMPUS_AUTH_ROLECLAIM=https://hippocampus.example/roles     # matched literally (top-level)
```

Because the role claim is a URI-shaped **top-level** key, the resolver matches it literally; the
nested dotted-path lookup is what makes Keycloak's `realm_access.roles` work. One resolver, both
providers — see [Authorisation](https://github.com/fastbean-au/hippocampus/blob/main/docs/configuration.md#authorisation).

The generators authenticate to Auth0 with the same flags plus `--oidc-audience <API Identifier>`.

## Running the stacks

Each compose file here is a self-contained project: one or more hippocampus services (Postgres +
OpenSearch), a Keycloak IdP, and the otel-lgtm telemetry stack, all behind **Caddy**, which
terminates TLS (automatic Let's Encrypt) and routes by hostname. The **combined** stack is the one
that is hosted, and the one to reach for — five consoles sharing a single Caddy, Keycloak, Grafana,
Postgres and OpenSearch (see [Every console on one
domain](#every-console-on-one-domain-the-combined-stack)). The single-console **book** and **logs**
files run the same servers with a proxy and an identity provider each, which is the arrangement the
per-cloud runbooks describe.

### The split-issuer fix

`auth.issuer` must be the one URL both the browser and the service reach (see [the one issuer
rule](#the-one-issuer-rule)). Caddy provides it: it joins the compose network with the public
hostnames (`${DOMAIN}`, `auth.${DOMAIN}`, `grafana.${DOMAIN}`) as **network aliases**, so the
hippocampus container resolves `auth.${DOMAIN}` to Caddy and reaches Keycloak at exactly the URL the
browser uses via public DNS. The compose sets `HIPPOCAMPUS_AUTH_ISSUER`/`_UI_ISSUER` and Keycloak's
`KC_HOSTNAME` to that same `https://auth.${DOMAIN}` value.

> Do **not** substitute a `*.localhost` hostname here: libc and Go resolve the `.localhost` TLD to
> loopback (RFC 6761) and never consult the compose DNS, so the container would dial itself instead
> of Caddy. Use a real domain (below), or `/etc/hosts` aliases for a non-`.localhost` name locally.

### Deploy (public domain)

Point DNS A/AAAA records for `${DOMAIN}`, `auth.${DOMAIN}`, and `grafana.${DOMAIN}` at the VM, open
ports 80 and 443, then before first run **change the two demo secrets**: Keycloak's admin password
and the `hippocampus-gen` client `secret` in
[`showcase/keycloak/realm-hippocampus.json`](../showcase/keycloak/realm-hippocampus.json) (the realm's
console `redirectUris` already list a `https://<console>.hippocampus.example/ui` placeholder per
console — change these to your domains too).

> **The realm is imported only on first boot.** Keycloak runs `start-dev --import-realm`, which
> imports [`realm-hippocampus.json`](../showcase/keycloak/realm-hippocampus.json) only into an **empty**
> data volume — editing the file after the volume exists has no effect. If you change `redirectUris`
> (or any realm setting) on an already-running stack, drop just the Keycloak volume and bring it back
> up so it re-imports: `podman compose -f <file> down`, then remove that stack's Keycloak volume by
> name (`book-keycloak-data` / `logs-keycloak-data` / `combined-keycloak-data`, prefixed by the
> compose project — find it with `podman volume ls`) so Postgres/OpenSearch survive, then
> `podman compose -f <file> up -d`.

```sh
BOOK_DOMAIN=book.example ACME_EMAIL=you@example.com \
  podman compose -f showcase/compose.showcase-book.yaml up --build -d

LOGS_DOMAIN=logs.example ACME_EMAIL=you@example.com \
  podman compose -f showcase/compose.showcase-logs.yaml up --build -d
```

Sign in to `https://book.example/ui` as `demo` (password `demo`) and browse the read-only
console.

### The Bluesky demo

The combined stack's third console is the only one running on data nobody here controls. Posts come
from **two curated feed generators**, read over HTTP, while the **likes and reposts that reinforce
them arrive on the public Jetstream firehose**:

| Feed                                                                                                                                                                                                                                                             | Bridge                                 | Override                 |
| ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------- | ------------------------ |
| [📰 Trending News](https://bsky.app/profile/did:plc:kkf4naxqmweop7dv4l2iqqf5/feed/news-2-0) — headlines from verified news organisations, by [@aendra.com](https://bsky.app/profile/aendra.com)                                                                  | `hippocampus-bluesky-bridge`           | `BLUESKY_FEED`           |
| [WorldNews](https://bsky.app/profile/did:plc:3sn6bogankaicebzdb7liro3/feed/aaajaq4ut77am) — world coverage from Reuters, AP, the Guardian, the BBC, Al Jazeera and about fifteen others, by [@allyann.bsky.social](https://bsky.app/profile/allyann.bsky.social) | `hippocampus-bluesky-bridge-worldnews` | `BLUESKY_FEED_WORLDNEWS` |

`--feed` takes a **single** at:// URI — one feed per process — so a second feed is a second container,
not a second flag. Both write into the **same service and the same store**; see
[Two feeds, one store](#two-feeds-one-store) for how the work is divided between them.

That split is the point. Every post is stored with the same significance, so nothing about a post
itself decides whether it survives; only the engagement that follows it does, arriving as
`RecallMemories` calls. Because a memory's id **is** the post's `at://` URI and a like names its
target by that same URI, the two streams need no correlation state at all.

Three settings make it legible:

- **Backfill with seeded recall counts.** The whole feed (~500 headlines) is read at startup, and
  each post's already-observed engagement is carried across as a damped recall count
  (`round(log1p(likes + reposts))`). Without that, a visitor arriving in the first hours would see
  several hundred headlines all looking equally untouched, because those likes happened before the
  bridge was watching and the firehose will never replay them.
- **Topic links.** `--topic-links` relates posts that share terms taken from the article URL's slug —
  a keyword list someone wrote by hand — so a story several outlets covered becomes a cluster.
- **Spreading activation.** `consolidation.linkRecallPropagation: 0.25` is what makes those links do
  something: a like on one outlet's coverage pulls its related coverage a quarter of the way back
  toward "just recalled" too. A story survives as a cluster where a lone post with the same
  engagement does not.

It needs **no generator container**: the bridges are both the loader and the load. They are also the
only components here authenticating with the **OIDC client-credentials grant** rather than a static
token, because a long-running bridge whose token expires does not stop — it keeps consuming and fails
every write silently. Each mints and refreshes its own against the shared realm, under its own
`client_id` (`hippocampus-bluesky-bridge` / `hippocampus-bluesky-bridge-worldnews`) so the Deployment
tab draws them as two components rather than one — they share `GEN_SECRET`, differing by id and not by
secret.

#### Two feeds, one store

The WorldNews bridge is deliberately **not a twin** of the Trending News one. Everything that reads
the firehose is left to the first bridge, because both see the same public stream and would otherwise
act on it twice. So the second runs `--recall=false --honour-deletes=false`, and narrows its
(unavoidable) Jetstream subscription to the feed owner's near-silent repository with `--dids`:

- **Reinforcement is blind by id.** A like names its target's `at://` URI and the service reinforces
  whatever it holds, so the first bridge already reinforces WorldNews posts — the store is shared.
  Two recallers would count every like **twice**, inflating every recall count against the backfill's
  one-shot seeds.
- **Deletes are blind by id** in exactly the same way, and are likewise already honoured for these
  posts by the first bridge.
- **The trade:** this feed is only as reinforced as `hippocampus-bluesky-bridge` is alive. Nothing in
  the second bridge replays engagement, so while the first is down these posts decay unopposed. It
  also logs the `--feed with --dids receives no engagement at all` warning on startup — here that is
  the intent, not the mistake it warns about.

They share the **group** (`news`) on purpose. The feeds overlap heavily — both aggregate the same wire
services — and a duplicate write is an idempotent `AlreadyExists`, so whichever bridge saw a shared
story first owns it; splitting the groups would file the same story differently from one hour to the
next. `feed=worldnews` metadata records the source where it can be recorded: on the posts only that
feed carried. Its absence means Trending News reached the story first. The two are cleanly separable
in **telemetry** regardless, by `--metrics-group` (`bluesky` / `bluesky-worldnews`).

Threads stay a Trending News feature: reply capture matches against the capturing process's **own**
index of stored posts, so the second bridge runs no `--events`/`--capture-replies` and its headlines
live or die on engagement alone.

**Threads.** The Trending News bridge runs `--events thread --capture-replies`, so a feed post opens an event and
the public's replies to it are stored as memories **in that event** — the store's own shape used as
intended: the post is the thread, the responses are what it accumulated. Replies arrive at
`--capture-significance 3` against a headline's 10, so they are worth keeping without being worth as
much as what they answer, and a thread thins back to its head rather than going all at once. Captured
replies are deliberately left out of `--topic-links` (a reply carries no article card, and relating on
its body relates posts that merely argue alike).

Threads are also what makes this the one demo that **summarises itself**: an event that has gathered
three or more replies is a candidate, and the sleep cycle condenses it with the embedded LLM rather
than waiting for a client to supply the text — see
[Auto-summarisation](#auto-summarisation-bluesky).

This needs the **unfiltered** Jetstream subscription, which is why there is no `--dids` on _that_
bridge and must not be: `wantedDids` selects on the repository a record was written in, and a reply —
like a like — lives in the replier's own repository rather than the post author's. Adding one would
silently take away both the replies and every scrap of engagement. The WorldNews bridge carries a
`--dids` for exactly the inverse reason: it consumes no engagement at all, so narrowing its
subscription costs nothing and saves a second copy of the whole public firehose.

**Tuning note.** Capacity is **store-wide**, not per group or per feed, so the second feed competes
for the same `capacityMemories: 1600` / `capacityBytes: 850000` as the first: expect faster eviction
and shorter effective lifetimes than the figures below until the caps are re-measured against the
combined inflow (the overlap between the two feeds absorbs some of it, but not all). The Decay tab
after a day is the answer, as ever. The feeds deliver roughly 70 posts an hour each, not 70 a second, so
`config.showcase-bluesky.json` runs a much slower clock than the book and logs configs
(`unitsOfAgeInDays: 0.125`, about three hours per age unit: an unengaged headline lasts ~6 hours, a
well-liked one a day or more; a reply, at significance 3, under two hours). The capacity figures
(`capacityBytes: 850000`, `capacityMemories: 1600`) are an **estimate** — Postgres `UsedBytes` is a
live-row estimate, not a file size, and they were raised from 500000/900 to make room for captured
replies without re-measuring — so check the console's Decay tab after a day and adjust: if capacity
pressure sits at ×1.00 and eviction never fires, the caps are above the equilibrium and want
lowering.

**The forgotten log is on here** (`consolidation.tombstones.enabled`), and only here. It is what
makes that tuning check answerable: the Decay tab's dry run says what is _about_ to go and
`ExplainConsolidation` says where a memory stands, but neither can speak about a post that has
already gone — so without it, "the caps are too low" and "the feed went quiet" look identical after
the fact. This is the demo that earns it, because it is the one whose store is capacity-bound and
whose losses are the point. The bounds are the defaults (`maxRows: 100000`, `maxAgeInDays: 30`); the
log carries no post bodies, is excluded from the store's measured size, and so cannot itself raise
the capacity pressure it is there to explain.

**A visitor cannot see the panel**, though — `GetForgottenMemories` is `admin` (`auth/authz.go`) and
the realm's `demo` user holds `reader`, so the Decay tab hides the forgotten-log card for everyone
who logs in at the console. What the setting buys today is that the log is _being recorded_ (and the
`hippocampus.tombstones` metrics with it), so the history exists to look at; showing it to visitors
would mean granting `demo` the `admin` tier, which also hands them `DeleteForgottenMemories`,
`Sleep` and the transfer RPCs. That is a realm change and a deliberate one — it is not implied by
turning the log on.

**Deliberately not `minimumRetentionInDays`.** It is the tempting knob for keeping a thread's head
alive while its replies arrive, but it is measured in **whole days** and is a hard floor that
overrides the capacity target. The smallest usable value, 1, is eight age units against a headline's
natural two: it would suspend forgetting entirely for 24 hours while the retained set grew past
`capacityBytes`, where eviction is powerless to recover it. Reply reinforcement already does the job
it would be reached for — each reply recalls the root, resetting its decay clock and adding
`recallSignificanceWeight` to it.

### The agent pair — one workload, two stores

`agent.${BASE_DOMAIN}` and `agent-flat.${BASE_DOMAIN}` are **one demonstration, not two**. A single
writer (`hippocampus-gen-agent`) sends byte-for-byte identical memories to both — same ids, bodies,
events and links, arriving and recalled at the same moments — and the only difference is that the
flat store is told every memory is equally significant.

That single difference is enough to make it a different algorithm. Every decay method divides
significance by a function of age, so with a **constant** significance the ordering reduces to pure
recency: the flat store is an LRU store, arrived at by configuration rather than by a different
implementation. The two `config.showcase-agent*.json` files are byte-identical apart from their
OpenSearch index name, so nothing that differs between the consoles comes from the configuration.

**What to do with it:** open both, search each for the same thing, and look for a memory that is old
but was written as significant. It is present in one and gone from the other. The measured version of
that comparison, with the cache-replacement baselines it was scored against and its limitations, is
[Retention quality](https://github.com/fastbean-au/hippocampus/blob/main/docs/retention.md).

**One writer, deliberately.** Two writers would drift — different traces, different arrival times —
and the comparison depends entirely on the two stores having received exactly the same thing.
`--flat-address` is the second target.

**The replay speed and the decay clock are coupled.** `--sim-days-per-wall-minute 5` in the compose
file must match `consolidation.unitsOfAgeInDays` (0.000138888889) in _both_ configs. The writer reads
the setting back at startup and refuses to run if they disagree, naming the value to use, so a drift
between them fails loudly rather than quietly measuring a decay rate nobody chose.

> **Adding the pair to an already-running stack needs the databases created by hand.**
> `showcase/postgres/init-showcase-combined.sql` runs **once, on first boot** of the Postgres
> container. A cluster that predates this pair will not have `hippocampus_agent` or
> `hippocampus_agent_flat`, and both services will restart-loop until they exist:
>
> ```sh
> sudo podman exec showcase_postgres_1 psql -U hippocampus -c 'CREATE DATABASE hippocampus_agent'
> sudo podman exec showcase_postgres_1 psql -U hippocampus -c 'CREATE DATABASE hippocampus_agent_flat'
> ```
>
> New DNS is needed too — `agent.` and `agent-flat.` — or Caddy cannot issue their certificates.

### The observer — an agent that chooses what matters

`observer.${BASE_DOMAIN}` is the only demonstration here whose significance is chosen by an **agent**
rather than by a generator. Each cycle `hippocampus-gen-observer`:

1. reads what is new in the **Bluesky** store,
2. **recalls its own prior conclusions** from the observer store (a reinforcing search, so what it
   keeps returning to decays more slowly),
3. asks the local model for one observation and how much it matters, on a five-band scale,
4. stores that observation at a significance derived from the band.

The bands are spread **geometrically** (1,000 / 3,000 / 9,000 / 27,000 / 81,000), because every decay
method divides significance by a function of age and so compares it as a ratio — evenly spaced
values would leave the notes the agent judged most important the ones the store could least tell
apart. With this store's clock that gives:

| The agent judged it | Significance | Gone in about |
| :------------------ | -----------: | ------------: |
| trivia              |        1,000 |      10 hours |
| routine             |        3,000 |      1.2 days |
| notable             |        9,000 |      3.6 days |
| significant         |       27,000 |       11 days |
| landmark            |       81,000 |       32 days |

**It reasons with the local `ollama` already on this host**, so it costs nothing per cycle and needs
no API key. That is also why the prose is plain: the judgement being asked for is five bands of
importance, which is within a small model's reach in a way that good writing is not. `OBSERVER_MODEL`
selects the model, and it must be pulled on the host first:

```sh
sudo podman exec showcase_ollama_1 ollama pull qwen2.5:1.5b
```

> **The generative model is shared with the Bluesky demo's auto-summariser, and should stay shared.**
> `ollama` keeps a model resident for five minutes after use and both fire more often than that, so
> two _different_ generative models meant two permanently resident copies. Running a 3b here and a
> 0.5b there put three models in memory (the third being book's `all-minilm` embeddings, a different
> KIND of model that cannot be shared — its 384 dimensions are baked into the OpenSearch k-NN index),
> about 12 GB resident and roughly 60% of a four-core host's CPU. Generations then ran slowly enough
> that this agent hit its timeout and retried, which made it worse again.
>
> One shared generative model plus the embedding model is **two** resident models, not three. Keep
> `OBSERVER_MODEL` and `llm.model` in `config.showcase-bluesky.json` in step; 1.5b is the chosen
> size because 0.5b does not reliably follow the reply format or the "do not repeat" instruction, and
> 3b is what made the host unaffordable.

**Its own store, not the Bluesky one.** The Bluesky store is capped at 1,600 memories on measured
figures; agent notes written into it would displace the posts that demo is about. Keeping them apart
also means the observer's conclusions decay on their own terms rather than the feed's.

**The reply is treated as a suggestion, not a contract.** A small model asked for a fixed shape will
sometimes not produce it, so the parser accepts reordered fields, markdown decoration and leading
chatter, and falls back to the middle band when no rating is given. An empty note is the one
unrecoverable case.

### The callback queue — the push half of forgetting

The observer store is the only one here with `callbacks.enabled`, and it is the only place in this
showcase where the store **tells somebody** what it forgot rather than waiting to be asked.

Every other transparency surface in Hippocampus is pull: `PreviewConsolidation` asks what a cycle
_would_ take, `ExplainConsolidation` where one memory stands, `GetConsolidationStatus` when the next
cycle is due, `GetForgottenMemories` what went. Callbacks are the push half — one HTTP POST per
deletion batch and one per sleep cycle, out of a **persisted queue** with retry state, a bounded
backlog and an abandon path.

The receiver is `hippocampus-callback-sink`: a `caddy:2` container that answers `204` to
`POST /callbacks` and does nothing else. That is the entire design. What is being demonstrated is the
queue, not the receiver, and the queue's interesting behaviour is all in conditions a test constructs
artificially and a live demo produces for free — a receiver that goes away for an hour, a cycle that
forgets thousands of memories at once, a restart mid-backoff. Its rationale (why Caddy, why
unauthenticated, why not the front Caddy) is written up in
[`showcase/caddy/Caddyfile.callbacks`](../showcase/caddy/Caddyfile.callbacks).

**Watch it in Grafana.** The provisioned dashboard's _Callbacks (push feed)_ row carries the queue
depth, the delivery rate by kind and outcome, and the delivery duration. At rest the depth sits near
zero and ticks up for a moment after each cycle; `sleep_completed` arrives once per cycle whether or
not anything was forgotten, because "the cycle ran and took nothing" is information, and its absence
is indistinguishable from a consolidator that has stopped.

**Watch the deliveries themselves** in the sink's access log — the delivery kind rides in a header,
so it is legible without the body:

```sh
sudo podman logs --tail 20 showcase_hippocampus-callback-sink_1 |
  jq -r 'select(.msg == "handled request") |
         [.status, .request.headers["X-Hippocampus-Callback-Kind"][0]] | @tsv'
```

**Take the receiver away**, which is the demonstration:

```sh
sudo podman stop showcase_hippocampus-callback-sink_1
```

Nothing breaks. The store keeps forgetting; each delivery fails, has its attempt count raised and its
next attempt pushed out on a jittered exponential backoff, and stays on the queue. The depth climbs,
and `hippo callbacks queue` (or `GET /v1/callbacks/queue`) shows the attempt counts and the receding
deadlines. Start it again and the backlog drains on its own within a pass or two, with `queued_at`
still reporting the original deletion instant rather than the delivery attempt. Delivery is
**at-least-once**, so a receiver that matters must be idempotent; this one is trivially so.

Leave it down long enough and the second half shows: the queue's caps — here `maxAgeHours: 6` and
`maxRows: 200000`, tightened from the six-hourly-to-daily defaults so the behaviour is reachable in an
afternoon — begin discarding the oldest undelivered deliveries. That is logged at Warn and counted,
and it is the one discard in this system with no backstop: nothing re-derives an abandoned callback,
because the memory it describes is already gone.

**Nothing gates on the sink.** There is no `depends_on` in either direction: the observer must not
stop working because its receiver is down (surviving exactly that is what the queue is _for_), and the
sink must not acquire a podman `--requires` edge, which is what would make it impossible to stop on
its own.

### Drive it with the generators

The generators ship as published container images —
`ghcr.io/fastbean-au/hippocampus-gen-{book,logs,agent,observer,random}:latest`, built by the
[`hippocampus-gen`](https://github.com/fastbean-au/hippocampus-gen) repo's CI. The
[combined stack](#every-console-on-one-domain-the-combined-stack) runs the `book`, `agent` and
`observer` images **as services** (the bluesky console is fed by the bridges instead, which come from
the hippocampus repo), so it is self-driving with no extra step. For the standalone `book`/`logs`
stacks above, run the matching image against the published gRPC port, authenticating to Keycloak as
the `hippocampus-gen` client (admin tier — the book path calls `Purge`/`Sleep`):

```sh
# book: reload + summarise every 24h, spread across 2h, ageing live
podman run --rm ghcr.io/fastbean-au/hippocampus-gen-book:latest -s <vm>:50051 \
  --loop --period 24h --reset --pace-window 2h --live --summarize \
  --oidc-issuer https://auth.book.example/realms/hippocampus \
  --oidc-client-id hippocampus-gen --oidc-client-secret "$GEN_SECRET"

# logs: a steady trickle the sleep cycle keeps reaping
podman run --rm ghcr.io/fastbean-au/hippocampus-gen-logs:latest -s <vm>:50052 --live --rate 120 \
  --oidc-issuer https://auth.logs.example/realms/hippocampus \
  --oidc-client-id hippocampus-gen --oidc-client-secret "$GEN_SECRET"
```

The book generator's `--reset` purges the store at the start of every cycle, and its first cycle runs
immediately — so a fresh start clears any existing events and memories before loading.

### Every console on one domain (the combined stack)

The single-console compose files above each ship their _own_ Caddy binding `:80`/`:443` and their own
Keycloak on an `auth.` subdomain — a full set of everything per console, across a domain each. That
does not scale past two, so the hosted showcase runs the combined stack
[`showcase/compose.showcase-combined.yaml`](../showcase/compose.showcase-combined.yaml)
(Caddyfile [`showcase/caddy/Caddyfile.combined`](../showcase/caddy/Caddyfile.combined)), which folds
**all five consoles** into a single compose project: **one Caddy** (two Caddys cannot share the host
ports), **one shared Keycloak**, **one shared Grafana**, and **one shared pair of data stores** — a
single Postgres (a database per console) and a single OpenSearch (an index per console), so the host
runs one of each rather than five. The landing site and the configuration builder ride on it too.
Everything hangs off a single `BASE_DOMAIN`:

```sh
BASE_DOMAIN=hippocampus.example ACME_EMAIL=you@example.com \
  podman compose -f showcase/compose.showcase-combined.yaml up --build -d
```

That serves eight subdomains of the one domain — point A/AAAA records for each (or a single
`*.${BASE_DOMAIN}` wildcard) at the host:

| Subdomain                       | Serves                                                       |
| ------------------------------- | ------------------------------------------------------------ |
| `bluesky.${BASE_DOMAIN}`        | the Bluesky console (`/ui`), gRPC on `:50053`                |
| `book.${BASE_DOMAIN}`           | the book console (`/ui`), gRPC on `:50051`                   |
| `agent.${BASE_DOMAIN}`          | the agent console (`/ui`), gRPC on `:50054`                  |
| `agent-flat.${BASE_DOMAIN}`     | its flat-significance twin (`/ui`), gRPC on `:50055`         |
| `observer.${BASE_DOMAIN}`       | the observer console (`/ui`), gRPC on `:50056`               |
| `auth.${BASE_DOMAIN}`           | Keycloak — **shared**, one realm serving every console       |
| `grafana.${BASE_DOMAIN}`        | Grafana — **shared**, every service's telemetry in one place |
| `config-builder.${BASE_DOMAIN}` | the configuration and deployment wizard (see below)          |

> **The logs demonstration was retired from this combined stack** once the agent pair began showing
> the same thing — significance deciding what survives — with a _control_ to compare against, which
> the logs stream never had. It remains available as a stack of its own
> ([`compose.showcase-logs.yaml`](../showcase/compose.showcase-logs.yaml)), and the `logs` generator
> is unchanged; only the hosted console is gone.

Each of those is a whole application with its own navigation, so the landing page opens them in a new
tab and the visitor's original tab stays on the site. Grafana additionally carries its own way back:
`install-ubuntu.sh` renders `observability/hippocampus-dashboard.generated.json` (mounted via
`GRAFANA_DASHBOARD_FILE`) with a dashboard link to `https://${BASE_DOMAIN}`, so a visitor who arrives
straight at `grafana.${BASE_DOMAIN}` — which opens on that dashboard, Grafana's configured home — has
a button home. The tracked dashboard ships `"links": []`, so a hand run, and the standalone book/logs
stacks that have no landing page, get no link rather than a dead one.

Grafana **alerts** as well as draws. `observability/alerting/` is mounted as Grafana's alerting
provisioning directory, so the project's shipped alert rules — the ones the hippocampus repo's
`deploy/observability/README.md` tables — actually evaluate here, under _Alerting > Alert rules_. No
contact point is provisioned (there is nowhere to send them), so they surface in the UI rather than
notifying. `alerting/alerting-rules.yaml` is a **byte-for-byte copy** of the hippocampus repo's
`deploy/compose/observability/alerting-rules.yaml`, so keeping it current is a `cp` and checking it
is a `diff`; re-copy it after a release that touches the rules. The host's own rules sit beside it in
`alerting/showcase-alerting-rules.yaml`.

Grafana reads those rules only at startup. The directory is mounted whole, not file by file, because
a file mount is pinned to the file it found at start and `git pull` replaces files: until 2026-12-30
a pulled rule change sat on the host while Grafana went on evaluating the old one. The Octopus
preflight runs `showcase/reload-alert-rules.sh` after it pulls, which checks the container sees the
host's files and has Grafana reload them through its admin API, with no restart (a restart of
otel-lgtm also wipes Prometheus' history). By hand: `sudo ./showcase/reload-alert-rules.sh`.

Visitors reach Grafana anonymously as **Viewers**: they can browse the dashboards and use Explore, but
cannot save anything. The image's own default is to make the anonymous user an org Admin, which until
2026-12-30 let any visitor rewrite or delete the alert rules the watchdog depends on. The admin
password is `GRAFANA_ADMIN_PASSWORD` in the unit's env file, generated by `install-ubuntu.sh`.

Standing this up is what found the rules' aggregation bug. They used to aggregate with a bare
`sum()`/`max()` over the whole datasource — right for one store with replicas, which is the topology
they were written for, and wrong here, where five independent stores share one collector. It was not
the dilution the rule files described but genuine cross-wiring:
`HippocampusStoreDiskFarAboveEstimate` evaluated to `agent`'s disk over `agent-flat`'s used bytes, a
ratio belonging to neither store. Every rule now aggregates `by (service_name)`, which is why
[`observability.serviceName`](../showcase/config.showcase-agent.json) is set per instance here — an
unset one falls back to `hippocampus` and merges the five back together.

The **config builder** is the odd one out: not a demo instance but a tool. It is the
`ghcr.io/fastbean-au/hippocampus-config-wizard` image — a static single-page app (source:
`cmd/config-wizard` in the [hippocampus](https://github.com/fastbean-au/hippocampus) repo) that walks
a visitor through a `config.json` and generates the deployment artefacts to carry it, entirely in
their browser. It holds no state, reaches no service, and makes no outbound request, so it sits on
the `shared` network with nothing else attached to it and needs no authentication. Since the config
it builds may contain the visitor's own secrets, that everything-client-side property is the point —
say so if you adapt this page.

The apex `${BASE_DOMAIN}` itself is also reverse-proxied, to the `hippocampus-site` landing-page
service (`hippocampus-site:80` by default, overridable with `SITE_UPSTREAM`). That service is part of
this stack — a static site built from the repo-root `Containerfile` and brought up with the demos, so
`up --build` deploys it too. Override `SITE_UPSTREAM` (or drop the service) and the apex returns 502
while every subdomain above keeps working.

Why this works with no config-file changes:

- **Shared Keycloak, one issuer.** Both services set
  `HIPPOCAMPUS_AUTH_ISSUER`/`_UI_ISSUER` to `https://auth.${BASE_DOMAIN}/realms/hippocampus`, and the
  shipped realm's console client already lists **every** console's `/ui` redirect URI and one
  `hippocampus-gen` client — so a single Keycloak covers them all. The [split-issuer](#the-split-issuer-fix)
  Caddy alias for `auth.${BASE_DOMAIN}` is what lets the containers reach it at the browser's URL.
- **Shared stores, isolated data, reused configs.** All five consoles share one Postgres and one
  OpenSearch container, but stay logically isolated: the shared Postgres hosts a database per console
  (`hippocampus_book` / `_bluesky` / `_agent` / `_agent_flat` / `_observer`, created on first boot by
  [`postgres/init-showcase-combined.sql`](../showcase/postgres/init-showcase-combined.sql)) and each
  service uses its own OpenSearch index (`book-memories`, `bluesky-memories`, and so on). Separate
  databases keep
  each consolidating instance's [single-consolidator](https://github.com/fastbean-au/hippocampus/blob/main/README.md#horizontal-scaling) advisory
  lock from colliding; a shared cluster is otherwise fine. So each
  [`config.showcase-*.json`](../showcase/) is still reused **verbatim** — the per-console
  DSN database name and index name are supplied as `HIPPOCAMPUS_STORAGE_POSTGRES_DSN` /
  `HIPPOCAMPUS_OPENSEARCH_INDEX` env overrides rather than by editing the configs.

Unlike the standalone stacks, the combined stack runs the **generators as containers**
(`hippocampus-gen-book` / `hippocampus-gen-logs`), so the single `up -d` above brings up a
**self-driving** showcase — the servers _and_ the load that feeds them, with no host processes or
systemd units. Both authenticate as the `hippocampus-gen` client to the shared issuer
`https://auth.${BASE_DOMAIN}/realms/hippocampus`, reaching it (via the Caddy alias) and their target
service by name over the shared network. They wait for Keycloak to report healthy — the stack enables
`KC_HEALTH_ENABLED` and gates the generators on it — so the book's first cycle doesn't miss its token
and idle a whole period. Override `GEN_SECRET` to match the realm if you change the demo secret. For a
real domain, set `BASE_DOMAIN` and change the console client's `redirectUris`/`webOrigins` in the
realm to match, along with the demo secrets.

#### One-command install on a fresh VM

On a clean **Ubuntu 24.04 (minimal)** host, [`showcase/install-ubuntu.sh`](../showcase/install-ubuntu.sh)
does the whole thing: it installs Podman + the compose provider, records the base domain and ACME
email, and registers a systemd unit that brings the combined stack up at boot (and back up after a
reboot — the containers' `restart: unless-stopped` handles crashes in between):

```sh
sudo ./showcase/install-ubuntu.sh \
  --base-domain hippocampus.example \
  --acme-email  you@example.com
# --gen-secret <secret>   optional; must match the realm if you changed it
```

Point DNS for the apex plus the `bluesky.`/`book.`/`logs.`/`auth.`/`grafana.`/`config-builder.` subdomains at
the host (80/443
reachable) so Caddy can provision TLS, and the self-driving showcase comes up on its own.

#### Updating a running deployment

Pull the new commits into the host's checkout first:

```sh
cd "$(systemctl show -p WorkingDirectory --value hippocampus-showcase)"   # the unit's checkout
sudo git pull
```

**Landing-site-only change** (edited `index.html` / `assets/`, nothing else) — run the site deploy
script. It rebuilds the site image and swaps the container in behind the front Caddy **with no apex
downtime**: it brings up an overlapping second backend on the `hippocampus-site` network alias,
removes the old container, recreates the compose-managed one from the new image, then drops the temp
backend, so the apex always has a live upstream and the rest of the stack is never touched. It also
sources the same `EnvironmentFile` the unit uses, so `BASE_DOMAIN` et al. are the real values.

```sh
sudo ./showcase/deploy-site.sh
```

**Front-Caddy service change** (edited the `caddy` service in `compose.showcase-combined.yaml` —
`init` / `healthcheck` / `env` / `ports` — but nothing else) — run the Caddy deploy script. It
recreates **only** Caddy and the two generators that require it, leaving the backing services
(postgres, opensearch, keycloak, otel-lgtm, book, logs) and the landing site untouched:

```sh
sudo ./showcase/deploy-caddy.sh
```

A plain `podman compose up -d caddy` cannot stand in for this: on podman-compose 1.0.6 it walks
Caddy's whole `depends_on` tree and recreates postgres/opensearch/keycloak/otel/book/logs with it —
a full-stack bounce no lighter than the systemd restart below. The script scopes the blast radius
with `up --no-deps` (and removes the generators first, since their `--requires caddy` edge otherwise
refuses Caddy's removal, then recreates them once Caddy is healthy). Unlike `deploy-site.sh` there is
**a brief apex + subdomain blip** — Caddy owns host `:80/:443`, so no overlapping backend is possible.
For a **Caddyfile-only** change (routes/headers, no compose change) skip the recreate entirely and
reload in place, downtime-free: `sudo podman exec showcase_caddy_1 caddy reload --config /etc/caddy/Caddyfile`.

**A new generator image** (a fix landed in the separate
[`hippocampus-gen`](https://github.com/fastbean-au/hippocampus-gen) repo and its CI published a new
`hippocampus-gen-{book,logs}:latest`) — run the generator deploy script:

```sh
sudo ./showcase/deploy-generators.sh          # both; skips whichever is already current
sudo ./showcase/deploy-generators.sh book     # just one
```

Nothing on the host picks a new generator build up on its own, so this is the only path that ships
one. `podman compose up -d` reuses the local image; the unit's `ExecStartPost`
([`start-generators.sh`](../showcase/start-generators.sh)) only _starts_ the existing containers; and
even `systemctl restart hippocampus-showcase` — a full-stack outage — leaves the generators on the
stale image, because `--build` only rebuilds services that have a build context, not ones pinned to a
registry `image:`. The script pulls, recreates **only** the generators with `up --no-deps`, and then
verifies the running container actually carries the pulled image's
`org.opencontainers.image.revision` — which is what catches podman-compose's silent
`podman run` → `podman start` fallback onto the old image.

> **Recreating the book generator wipes the book store.** Its command carries `--reset` and `--loop`
> and the first cycle runs immediately, so it purges `hippocampus_book` and reloads Great
> Expectations across its 2h pace window — the book console looks sparse until it refills. That is
> inherent to recreating it, which is why the script **skips** a generator already running the pulled
> image unless you pass `--force`.

**Any other change** (compose file beyond the caddy service, other Caddyfiles, configs, image bumps
for the demo servers) — **restart the systemd unit**. Its `ExecStart` is `up -d --build`, so the
restart rebuilds any changed images and recreates the containers:

```sh
sudo systemctl restart hippocampus-showcase
```

`restart` runs the unit's `down` + `up -d --build` + `start-generators` in one step and — crucially —
loads the unit's `EnvironmentFile` (`/etc/hippocampus-showcase/showcase.env`), so `BASE_DOMAIN` and
`ACME_EMAIL` are the real deployment values. It is a full-stack bounce (≈1–2 min while Keycloak
re-inits), but it keeps every named volume, so the realm is **not** re-imported and no data is lost.

> **Do not reach for `podman compose ... up -d --build hippocampus-site` by hand** to redeploy the
> site. On this stack's podman-compose (1.0.6) it fails two ways — which is exactly what
> `deploy-site.sh` works around:
>
> - **No in-place recreate.** podman-compose 1.0.6 does not pass `--replace`, so it hits the existing
>   container's name and silently falls back to _restarting the old container_ — the rebuilt image
>   never goes live. (`deploy-site.sh` does the `rm` + recreate itself. This is only possible because
>   caddy no longer `depends_on` the site — that `--requires` edge previously made the site
>   un-removable without cascading through caddy and the generators, forcing a full-stack bounce.)
> - **It bypasses the `EnvironmentFile`.** A raw compose invocation does not read `showcase.env`, so
>   `BASE_DOMAIN` falls back to the compose default `hippocampus.example`. `deploy-site.sh` sources it.

Re-run the installer instead only when the change is to the **base domain, the gen secret, or the
Keycloak realm** — [`install-ubuntu.sh`](../showcase/install-ubuntu.sh) is what re-renders the realm and
re-imports it (dropping the Keycloak volume) as part of restarting the unit:

```sh
sudo ./showcase/install-ubuntu.sh --base-domain hippocampus.example --acme-email you@example.com
```

> The landing site is served with `Cache-Control: public, max-age=3600, must-revalidate`, so a
> browser that visited within the hour may show the old page until it revalidates; new visitors and
> crawlers (the OG image and meta tags) get the rebuilt page at once.

To tear it back down, [`showcase/uninstall-ubuntu.sh`](../showcase/uninstall-ubuntu.sh) reverses the
installer — it stops and removes the systemd unit, brings the stack down, and deletes the env file.
It keeps the named volumes (and images) by default so a re-install reuses the data; pass
`--remove-volumes` to wipe the showcase data, `--remove-images` to drop the pulled/built images, and
`--remove-packages` to purge Podman:

```sh
sudo ./showcase/uninstall-ubuntu.sh
# --remove-volumes   also destroy Postgres/OpenSearch/Keycloak/Grafana/Caddy data
# --remove-images    also remove the pulled/built images
# --remove-packages  also purge podman + podman-compose
```

> **Shared identity is the trade-off.** One realm means one set of users and one signing key across
> every console, so a token minted by signing in to the book console is also accepted by the agent
> service. That is fine for a demo; if you need consoles to be security-isolated, run the
> single-console stacks (and a domain each) instead.

#### Being told when it breaks

On 2026-10-19 the host's 48 GB root disk filled, Postgres crashed on `ENOSPC`, and every console
was down for about four days before anyone looked. Two things hid it, and each now has a fix.

**The disk filled unseen.** otel-lgtm keeps all of its data under `/data` in the container's
writable layer, and nothing bounded it: Tempo kept its default 14 days of traces, about 1.8 GB a
day here. Every bounce used to wipe it, so it only became a problem once the stack ran for more than
about eight days without one. The compose file now caps it (`TEMPO_EXTRA_ARGS` keeps two days of
traces, `PROMETHEUS_EXTRA_ARGS` caps the TSDB at 4 GB). A host-metrics pipeline
([`otelcol-host-metrics.yaml`](../showcase/observability/otelcol-host-metrics.yaml)) measures the root
disk, and [`showcase-alerting-rules.yaml`](../showcase/observability/alerting/showcase-alerting-rules.yaml)
alerts on it: a warning at 75%, critical at 85%, and a critical if the metric stops arriving, since
a disk rule with no data is silent rather than red.

**Nothing could say so.** Grafana has no contact point, and any check that runs on the host shares
the host's fate. The [watchdog workflow](../.github/workflows/watchdog.yml) runs on GitHub's runners
every 15 minutes instead. [`probe.py`](../.github/watchdog/probe.py) checks every host the Caddyfile
serves, and reads Grafana's alert state through its anonymous API, so a firing **critical** rule
counts too. That is how the disk alert reaches anyone at all. Warnings are not reported as they
fire, since several fire routinely on a demo this small. A warning that has fired for **3 days** or
more is reported once, though: an alert that fires for weeks cannot report a change, and nobody
opens Grafana to see it. The storage-shape warnings fired from 2026-10-24 to at least 11-11 without
anyone being told. Set the repository variable `WATCHDOG_WARNING_DAYS` to change the threshold.
Grafana's `activeAt` gives the firing time, and a Grafana restart resets it. So a warning is
reported only once it has stood that long since the last bounce.

While anything fails, the workflow keeps one open issue labelled `watchdog` that mentions the
repository owner, so GitHub notifies them by email and on the mobile app. It comments only when the
list of problems changes, and comments and closes the issue once every check passes. Long-standing
warnings get their own issue, labelled `watchdog-warning`, which works the same way. That way a
warning nobody can fix today never holds the outage issue open. [`report.sh`](../.github/watchdog/report.sh)
handles both issues. Run it by hand
from the Actions tab (**Watchdog** → **Run workflow**). Point it at another deployment with the
repository variable `SHOWCASE_BASE_DOMAIN`.

**A warning that stands by design** can be listed in
[`accepted-warnings.txt`](../.github/watchdog/accepted-warnings.txt), and is then not reported. Each
entry names the rule, the service, the last day it holds (`never` for no end date), and why. It
matches on rule and service together, so accepting bluesky's `HippocampusAncillaryStorageHigh` never
hides the same rule firing on another store. Once an entry's date passes, its warning is reported
again, with a line asking for the entry to be renewed or removed. An entry whose warning is not
firing at all is reported too, so a misspelt or forgotten entry surfaces rather than accumulating.
When the warning issue closes because what is left is accepted, its comment lists those warnings
rather than saying they recovered. The tests in
[`test_probe.py`](../.github/watchdog/test_probe.py) run on every change to the watchdog:
`python3 -I -m unittest discover -s .github/watchdog`.

> GitHub disables a scheduled workflow in a public repository after 60 days without a commit. A
> disabled watchdog is silent, so re-enable it under **Actions** if the repository goes quiet.

### A lite single stack (e2-micro)

The combined and single-console stacks all run Postgres + OpenSearch + Keycloak + otel-lgtm behind
Caddy — together with the models and the generators, that wants ~10 GiB of RAM. When that is too much (a single tiny VM, a throwaway demo), the **lite
stack** [`showcase/compose.showcase-lite.yaml`](../showcase/compose.showcase-lite.yaml)
(config [`showcase/config.showcase-lite.json`](../showcase/config.showcase-lite.json)) strips it to two
containers — hippocampus on **SQLite** plus Caddy — and moves auth to **hosted [Auth0](#auth0-saas)**,
so there is no JVM on the box. It fits a **0.25 vCPU / 1 GiB** machine (~500 MiB in use; the quarter
core, not RAM, is the limit). The trade-off is the two heavy sidecars: **no content-search tab**
(OpenSearch) and **no Grafana dashboards** (telemetry).

Because Auth0's issuer is a single public URL the browser and the container both reach, the lite stack
needs neither the [split-issuer](#the-split-issuer-fix) Caddy-alias trick nor an `auth.` subdomain —
just one A record for the console. Bring it up with your Auth0 tenant details:

```sh
LITE_DOMAIN=demo.example ACME_EMAIL=you@example.com \
  AUTH0_DOMAIN=your-tenant.us.auth0.com \
  AUTH0_AUDIENCE=https://hippocampus.api \
  AUTH0_CLIENT_ID=<console SPA client id> \
  AUTH0_ROLES_CLAIM=https://hippocampus.example/roles \
  podman compose -f showcase/compose.showcase-lite.yaml up --build -d
```

The full walkthrough — Auth0 setup, the machine-to-machine generator, and the systemd unit — is the
[lite section of the GCP runbook](showcase-gcp.md#a-lite-stack-for-an-e2-micro).

### Local evaluation without a public domain

Automatic HTTPS needs a real domain, so the full Caddy stack does not come up as-is on a laptop. To
try the pieces locally, run Keycloak directly (the [Keycloak](#keycloak-self-hosted) section's
`podman run`) and a SQLite instance with `auth.method: idp` pointed at
`http://localhost:8092/realms/hippocampus` — the arrangement the idp round-trip was verified against.
The [`docker/docker-compose.corporate.yaml`](https://github.com/fastbean-au/hippocampus/blob/main/docker/docker-compose.corporate.yaml) stack remains the quick, unauthenticated local demo.
