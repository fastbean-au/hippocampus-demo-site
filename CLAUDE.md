# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

This repo holds two things for the Hippocampus demo:

1. **The static landing page** — plain `index.html` + `assets/` (CSS, JS, favicon, `og-image.png`
   for social/link previews plus its `og-image.svg` source) at the repo root, alongside `robots.txt`
   and `sitemap.xml` for SEO. All served by Caddy. **There is no build step for the site itself**;
   the files are served as-is. The only build is the container image that packages them into Caddy.
   Each of these files is `COPY`-ed explicitly in `Containerfile`, so a **new top-level static file
   must be added there** or it won't ship in the image. `Containerfile` also stamps the sitemap's
   `<lastmod>` with the image build date at build time, so that value is not hand-maintained — the
   date checked into `sitemap.xml` is only a fallback for local, no-build previews.
2. **The hosted showcase** — the runnable demo stacks under [`showcase/`](showcase/) (book / logs /
   combined / lite compose files plus their configs, Caddyfiles, Keycloak realm, and Postgres init)
   and their documentation under [`docs/`](docs/) ([`docs/showcase.md`](docs/showcase.md) is the
   entry point, with per-cloud runbooks [`docs/showcase-gcp.md`](docs/showcase-gcp.md) /
   [`docs/showcase-oci.md`](docs/showcase-oci.md)). The stacks pull the published
   `ghcr.io/fastbean-au/hippocampus:latest` image — the Hippocampus source lives in the separate
   [`hippocampus`](https://github.com/fastbean-au/hippocampus) repo, not here. The **combined** stack
   is self-driving: it runs the data generators as containers
   (`ghcr.io/fastbean-au/hippocampus-gen-{book,logs}:latest`, from the separate
   [`hippocampus-gen`](https://github.com/fastbean-au/hippocampus-gen) repo), so a single `up -d`
   brings up the load too. All images (servers, sidecars, generators) publish multi-arch
   (amd64 + arm64). The **book** service additionally runs an `ollama` sidecar holding a small
   embedding model (`all-minilm`), which gives its console semantic and hybrid search alongside
   keyword; it is deliberately NOT wired to the logs service, since embedding sits on the write path
   and the logs generator's continuous trickle would spend the VM's shared CPU on the less
   interesting demo (see [`docs/showcase.md`](docs/showcase.md#semantic-search)). The realm is **read-only for visitors** (one
   `demo`/`demo` login); the generators write as the `hippocampus-gen` service account (`admin`) and
   the two Bluesky feed bridges as their own `hippocampus-bluesky-bridge` /
   `hippocampus-bluesky-bridge-worldnews` ones (`writer`, sharing GEN_SECRET) - separate because the
   Deployment tab draws an inbound component under the `client_id` it authenticated with, so one
   shared client would have merged them all into a single node. The **bluesky** service takes two
   curated feeds (Trending News, WorldNews) into ONE store: `--feed` is a single URI, so a second
   feed is a second bridge container rather than a second flag. Only `hippocampus-bluesky-bridge`
   reads the firehose - reinforcement and deletes are blind by id, so it already covers the whole
   shared store, and the WorldNews bridge runs `--recall=false --honour-deletes=false --dids` to
   avoid doing either twice (see [`docs/showcase.md`](docs/showcase.md#two-feeds-one-store)).
   The **observer** service is additionally the only one with `callbacks.enabled`: it POSTs what it
   forgets to `hippocampus-callback-sink`, a `caddy:2` container that answers 204 and does nothing
   else. The point is the persisted delivery queue's behaviour under real load — retries, backoff, a
   bounded backlog, an abandon path — so the receiver is deliberately trivial and deliberately
   separate, with no `depends_on` in either direction, so it can be stopped on its own (see
   [`showcase/caddy/Caddyfile.callbacks`](showcase/caddy/Caddyfile.callbacks) and
   [`docs/showcase.md`](docs/showcase.md#the-callback-queue--the-push-half-of-forgetting)).
   [`showcase/install-ubuntu.sh`](showcase/install-ubuntu.sh) stands the combined stack up on a fresh
   Ubuntu 24.04 host with a boot-persistent systemd unit (base domain + ACME email as options);
   [`showcase/uninstall-ubuntu.sh`](showcase/uninstall-ubuntu.sh) reverses it (keeping volumes and
   images unless `--remove-volumes` / `--remove-images` are given). The combined stack also publishes the
   **configuration wizard** at `config-builder.${BASE_DOMAIN}` (the
   `ghcr.io/fastbean-au/hippocampus-config-wizard` image, source `cmd/config-wizard` in the
   hippocampus repo) — a tool rather than a demo: a static page that builds a `config.json` and its
   deployment artefacts entirely in the visitor's browser, so it needs no auth, no store, and no
   network access beyond the front Caddy reaching it by name.

## Commands

```sh
# Format + lint (prettier, markdownlint, git-diff-check, trufflehog via Trunk)
trunk fmt <files...>
trunk check                      # whole repo
trunk check <files...>           # specific files

# Bring up the whole combined showcase — demos AND the landing site — in one project (the site is
# built from the repo-root Containerfile as the `hippocampus-site` service; requires a container engine)
podman compose -f showcase/compose.showcase-combined.yaml up -d --build

# Rebuild + redeploy just the site after editing index.html / assets (leaves the rest of the stack
# running, no apex downtime). Do NOT use `up -d --build hippocampus-site` for this: podman-compose
# 1.0.6 can't recreate the existing container in place and silently restarts the OLD one, so the
# rebuilt image never goes live. On a live host run this as root; it also loads the unit's env file.
sudo ./showcase/deploy-site.sh

# Pull the current hippocampus-gen images and recreate ONLY the generators, to ship a fix from the
# separate hippocampus-gen repo. Nothing else on the host pulls that image - `up -d` reuses the local
# copy, start-generators.sh only starts existing containers, and a unit restart rebuilds only
# build-context services - so this is the sole path that ships a generator change. It skips a
# generator already on the pulled image (pass --force to override) because recreating the BOOK
# generator re-runs its `--reset` and wipes the book store, which then reloads over ~2h.
sudo ./showcase/deploy-generators.sh          # both
sudo ./showcase/deploy-generators.sh book     # or just one

# Pull the current ghcr.io/fastbean-au/hippocampus image and move the SERVERS onto it, to ship a
# release from the separate hippocampus repo. Nothing else on the host does this — the scripts above
# cover the gen images, the front Caddy and the static site, and even a unit restart leaves the
# servers on the stale image. Like the generators, it skips a server already on the pulled image
# (`--force` to override), and `--dry-run` prints the blast radius without touching anything.
#
# The COST DIFFERS SHARPLY by selection, because compose stamps depends_on as podman `--requires`
# edges and podman will not remove a container something requires. `bluesky` is cheap: only its
# bridge requires it, so two containers move, the apex stays up and no store is touched. `book` or
# `logs` is expensive: caddy AND both generators require BOTH of them, so all four come down first —
# which means an apex outage of ~a minute and, because recreating gen-book re-runs its `--reset`, a
# purged book store that reloads over ~2h. There is no cheaper partial. The script states both costs
# and requires confirmation (`--yes` when there is no TTY) before it proceeds.
sudo ./showcase/deploy-servers.sh bluesky     # cheap: apex stays up, no store touched
sudo ./showcase/deploy-servers.sh             # all three; prompts about the apex + book store

# BOTH deploy scripts take `--version <tag>`, which is how a particular release is deployed and how
# one is rolled back; without it they ship whatever `:latest` resolves to at the moment they run, and
# the post-deploy assert can only confirm that something moved rather than that the requested thing
# did. It defaults to `latest`, so every invocation above is unchanged. A leading `v` is stripped (the
# git tag is `v0.40.1`, the image tag `0.40.1`), a release number is cross-checked against the image's
# version label before anything is torn down, and any other tag the registry carries works too.
#
# It is implemented by pulling the requested tag and then `podman tag`ging it onto the `:latest`
# reference the compose file names — compose creates containers from whatever that resolves to on the
# host and takes no per-run override, and editing the compose file instead would bounce the entire
# stack (see the diff_hashes note below). So after a pinned run this host's `:latest` means the pinned
# build until an unversioned run pulls again — which is also what makes the pin survive a reboot or a
# full-stack bounce, both of which recreate every container from the local `:latest`.
#
# `deploy-generators.sh` spans TWO release trains, so one `--version` cannot cover a mixed selection:
# the bluesky service and its bridges come from the hippocampus repo and carry release numbers, while
# the three generators come from hippocampus-gen, which has never been tagged and publishes only
# `latest`/`main`/`sha-<commit>`. Pin a generator with its `sha-<commit>` tag; a release number asked
# of one fails on the pull, during the plan, before anything is torn down.
sudo ./showcase/deploy-servers.sh --version 0.40.1 agent          # pin, or roll back, one service
sudo ./showcase/deploy-servers.sh --dry-run --version 0.40.1      # what that would move, changing nothing

# Recreate ONLY the front Caddy (+ the generators that require it) to apply a change to the
# `caddy` service OR to caddy/Caddyfile.combined, WITHOUT bouncing the backing services. It also
# recreates the callback sink (the second Caddy on the host), for the same bind-mount reason and at no
# cost — that container has no ports and no dependents. A plain
# `up -d caddy` recreates Caddy's whole depends_on tree (a full-stack outage); this scopes it with
# `up --no-deps` and never passes --force-recreate (see below). Brief apex blip — Caddy owns
# :80/:443, so no zero-downtime swap is possible. This is also the ONLY reliable way to apply a
# Caddyfile change on a host that updates by `git pull` (see the reload caveat below).
sudo ./showcase/deploy-caddy.sh

# Have Grafana re-read the alert rules in showcase/observability/alerting/ after a pull changed them,
# with no restart (an otel-lgtm restart wipes Prometheus' history). The directory is mounted whole, so
# the container sees pulled files; the script proves it does, then calls Grafana's provisioning-reload
# API with GRAFANA_ADMIN_PASSWORD from the env file. It skips the reload when the rules are unchanged
# since the last one (--force to override). The Octopus preflight runs it after every pull.
sudo ./showcase/reload-alert-rules.sh

# Every script above (and start-generators.sh) first unsets INVOCATION_ID (showcase/unit-cgroup.sh).
# podman keeps a container's conmon in its launcher's cgroup when that variable is set, as it is
# under any systemd unit, and the conmon then dies with the unit: on 2026-10-08 a deploy run under
# `systemd-run --collect` left every container it recreated a phantom. Unset, podman gives each
# conmon a scope of its own. So they are safe to run from ssh, nohup or a transient unit, and they
# REFUSE while the unit is stopped (start it instead). A --dry-run starts nothing and skips the
# check. After a deploy, check that every conmon is ALIVE; where it lives (the unit's cgroup or a
# machine.slice/libpod-conmon scope) is not a fault either way.

# Say whether the next `podman compose up` would be targeted or a FULL-STACK bounce, before running
# it: compares each container's io.podman.compose.config-hash label with the hash the compose file
# would produce, computed with the installed podman_compose module and the unit's env file. Read-only.
# --rev origin/main checks a pull before taking it. Exit 0 targeted, 1 full bounce, 2 cannot tell.
sudo ./showcase/check-compose-hash.sh --rev origin/main

# Install (or --uninstall) an Octopus Deploy Polling Tentacle, so Octopus can run the scripts above.
# Touches only the Tentacle - deliberately not part of install-ubuntu.sh, whose re-run bounces the
# stack. The API key comes from $OCTOPUS_API_KEY or --api-key-file, never a flag value; a registered
# Tentacle is left alone on a re-run. Its unit (octopus-tentacle.service) kills its whole cgroup on
# restart, so never upgrade the Tentacle mid-deploy. See docs/showcase-oci.md section 8.
OCTOPUS_API_KEY=API-... sudo -E ./showcase/install-octopus-tentacle.sh --server https://<instance>.octopus.app

# Local preview without a container engine (serves the repo root on :8000)
python3 -m http.server 8000

# Hold every copy of the combined stack's console list to the Caddyfile. Reads files only - no host,
# no containers - so it is safe anywhere, and it is worth running before a deploy and after any
# change that adds or retires a console. See "The console list is written down seven times" below.
./showcase/check-consistency.sh
```

`showcase/check-consistency.sh` is the check for the showcase itself. The watchdog has unit tests:
`python3 -I -m unittest discover -s .github/watchdog` (run by `watchdog-tests.yml` on any change to
it).

The live showcase is watched from outside by `.github/workflows/watchdog.yml` (every 15 min,
`.github/watchdog/probe.py`). It probes every host the Caddyfile serves, and reads Grafana's
critical rules anonymously. It opens one `watchdog` issue while anything fails and closes it on
recovery, and a separate `watchdog-warning` issue for any warning that has fired for 3+ days,
except those listed in `.github/watchdog/accepted-warnings.txt` (rule + service + end date or
`never`). The host's own rules (disk) live in `showcase/observability/alerting/showcase-alerting-rules.yaml`,
never in `alerting-rules.yaml`, which stays a byte-for-byte copy of the hippocampus repo's. See
[`docs/showcase.md`](docs/showcase.md#being-told-when-it-breaks).

## The console list is written down seven times

Which consoles the combined stack serves is recorded independently in the Caddyfile (the site
blocks), the compose file (the services, their published gRPC ports and the Caddy network aliases),
`postgres/init-showcase-combined.sql` (a database each), `keycloak/realm-hippocampus.json` (a console
redirect URI each), `docs/showcase.md` (the subdomain table), `install-ubuntu.sh` (the DNS
instruction it prints when it finishes) and `deploy-servers.sh` (what it can move onto a new image).
Nothing executes any of the others, and **adding or retiring a console means editing all seven.**

That is not hypothetical: when the `logs` console was retired on 2026-08-27 five of the seven went on
describing it, and the DNS instruction `install-ubuntu.sh` prints named a console that no longer
existed while omitting four that did — so a fresh install following it would have left
bluesky/agent/agent-flat/observer with no certificates, and nothing would have said so until a
browser refused the connection.

`showcase/check-consistency.sh` holds them together. **The Caddyfile is the authority**, because it
is the only one of the seven a visitor's request actually passes through. It checks in **both**
directions, because the two failures are different in kind: a console missing from a copy is a
console that half-works, while a console named by a copy but served by nobody is the `logs` case.
Run against the repo as it stood before the guard was written, it reports six disagreements.

What it deliberately does **not** cover is prose — the introduction of `docs/showcase.md` described a
"two independent stacks" deployment for two weeks after it stopped being one, and no structural check
can see that. Prose is a review problem; the seven lists are not.

## Deployment architecture (the important part)

The landing site does **not** run its own public web server. It rides on the combined showcase
stack, whose front Caddy owns `:80/:443` and terminates TLS. The site is now a **service in that
stack** (`hippocampus-site` in `showcase/compose.showcase-combined.yaml`), so a single
`podman compose -f showcase/compose.showcase-combined.yaml up -d --build` brings up the demos and
the site together:

- The site service is **built from the repo root** (`build.context: ..`,
  `dockerfile: Containerfile`) and baked into a self-contained `caddy:2` image, so it carries no
  host-path or cross-repo dependencies. It joins the `shared` network (`hippocampus-shared`) and
  the front Caddy reaches it by service name over container DNS — exactly how the
  `book` / `logs` / `auth` / `grafana` services are proxied.
- The **apex block** in `showcase/caddy/Caddyfile.combined` is
  `reverse_proxy {$SITE_UPSTREAM:hippocampus-site:80}`. `SITE_UPSTREAM` still lets you point the
  apex elsewhere; drop the `hippocampus-site` service and the apex simply 502s while every subdomain
  keeps working.

The integration lives in exactly two files —
`showcase/compose.showcase-combined.yaml` (the `hippocampus-site` service + the `shared` network)
and `showcase/caddy/Caddyfile.combined` (the apex block) — which must agree on the service name
`hippocampus-site` and the network name `hippocampus-shared`. The site rides **only** on the
combined stack; the `book` / `logs` / `lite` variants have no apex block or shared network.

`Caddyfile` (this repo, at the root) is the **site container's internal** config — plain HTTP on
`:80`, no TLS. `Containerfile` (also at the root) bakes the static files into `caddy:2`. Updating
copy means editing `index.html` / `assets/` and re-running `showcase/deploy-site.sh`, which rebuilds
the site image and swaps the container in behind the front Caddy with no apex downtime (it brings up
an overlapping second backend on the `hippocampus-site` network alias, removes the old container —
possible only because caddy no longer `depends_on` the site — then drops the temp backend). A plain
`podman compose up -d --build hippocampus-site` does **not** work on this stack's podman-compose
(1.0.6): with no `--replace` it hits the existing container's name and silently restarts the old one.

### podman-compose 1.0.6 traps (read before touching a deploy script)

Both of these bite silently — they report success while doing the wrong thing. See
`podman_compose.py` ~2053-2069; the deploy scripts route around them and verify the result.

- **Never pass `--force-recreate`.** Its handler is
  `if args.force_recreate or len(diff_hashes): compose.commands["down"](...)` — a **full-project
  `down`** that ignores `--no-deps` and the named service alike. Passing it to limit a recreate does
  the exact opposite and takes the whole stack down. Remove the one container you want replaced by
  hand, then `up -d --no-deps <service>` into the free name. The same `down` also fires whenever a
  container's stored config-hash differs from the compose file's current hash — i.e. after **any**
  edit to `compose.showcase-combined.yaml` — so a targeted `up` can still bounce unrelated services;
  `deploy-caddy.sh` restarts whatever it finds stopped rather than assuming containment.
- **A name clash degrades to `podman start`.** When `podman run` fails because the container name is
  taken, compose silently runs `podman start <name>` instead — reviving the **old** container, with
  its old image and its old bind mounts, while the log output still reads like a recreate. Always
  free the name first, and verify the container id actually changed afterwards.

### The Caddyfile bind mount goes stale on `git pull`

`caddy/Caddyfile.combined` is bind-mounted **as a file**, so the mount is pinned to that file's
inode when the container starts. The downtime-free reload:

```sh
sudo podman exec showcase_caddy_1 caddy reload --config /etc/caddy/Caddyfile
```

only picks up an edit that **kept the same inode** (`cat new > Caddyfile`). Anything that replaces
the file — `git pull`, `sed -i`, `mv`, most editors' write-new-then-rename — leaves the container
reading the **old** inode: the host file is new, the container's is not, and `caddy reload` logs
`"config is unchanged"` and exits **0**. Since this deployment updates by `git pull`, reload is
effectively unusable for Caddyfile changes there — use `sudo ./showcase/deploy-caddy.sh`, which
recreates the container and so re-resolves the mount. The script's `assert_caddyfile_fresh` compares
the mounted copy's checksum against the host's and fails the run if they differ.

## Constraints when editing

- **The Content-Security-Policy in `Caddyfile` is coupled to what the markup loads.** It currently
  assumes same-origin CSS/JS plus inline SVG only (`style-src` includes `'unsafe-inline'` solely
  for the one inline `style` attribute on the hidden SVG symbol sheet). Adding any external
  resource, inline `<script>`, or `data:`/remote image requires updating the CSP to match, or the
  browser will silently block it. The one exception in the markup is the
  `<script type="application/ld+json">` structured-data block: it is a non-executable data block,
  not a script, so `script-src 'self'` does not block it and no CSP change was needed for it.
- `assets/theme.js` is loaded **non-deferred in `<head>` on purpose** so the light/dark theme is
  applied before first paint (no flash). It reads a saved choice from `localStorage` (`hc-theme`),
  else the OS preference, and only tracks OS changes while the user has made no explicit choice.
- Assets are **not content-hashed**, so the `Cache-Control` header uses `must-revalidate` rather
  than long immutable caching — keep it that way unless fingerprinting is introduced.
