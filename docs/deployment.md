# Deployment - netram.kulesika.in

Single-VPS deployment of the Netram stack on the host `biranchi`
(`51.79.220.41`, Ubuntu, 11 GB RAM). This document describes the **current**
architecture. Where it disagrees with an older description, this document wins.

## 1. Topology

```
Internet ──▶ nginx  (:80/:443, TLS + Let's Encrypt)        ← the only edge
             │     (already on the host for other tenants)
             ├── https://netram.kulesika.in/*    ──▶ 127.0.0.1:3100  web
             │       pages · same-origin /api/* BFF · CCTV media proxies
             └── https://netram.kulesika.in/ws   ──▶ 127.0.0.1:3202  realtime
                                                        (WebSocket upgrade)

media plane (bypasses the BFF):
  netram-media :8189/udp + :8189/tcp  published publicly - WebRTC media
  (ICE/SRTP) flows browser ↔ MediaMTX directly. Only *signalling* is
  proxied, same-origin, through the web app.

internal only (never published):
  api :3001 · cctv-gateway :3003 · postgres · redis · minio
  MediaMTX :8888 (HLS) and :9997 (control API)
  facility rig: camera-sim + facility-nvr
```

### Why nginx and not the bundled Caddy

`docker-compose.yml` originally shipped a Caddy service that owned `:80/:443`.
That cannot work on this host:

1. nginx already owns `:80/:443` for other tenants, and two TLS terminators
   cannot share a port.
2. All other tenants' vhosts and certificates already live in that nginx.

nginx therefore remains the single edge and Netram is one more server block on
the shared listeners. Vhosts are selected by SNI/Host, so no other tenant is
affected. The Netram vhost deliberately does **not** declare `default_server` -
the existing default vhost on port 80 belongs to another tenant and must keep
answering unknown `Host` headers.

Config lives in `infra/nginx/`; `scripts/deploy-nginx.sh` installs it.

## 2. Container runtime - Docker

This deployment runs on **Docker Engine** with the Compose v2 plugin
(`docker compose`). Podman is not used.

Consequences that shaped the configuration:

| Constraint                              | Effect                                                                                                    |
| --------------------------------------- | --------------------------------------------------------------------------------------------------------- |
| nginx already owns `:80`/`:443`         | Edge is nginx on the host; a second TLS terminator cannot share the port, so Netram publishes loopback only |
| `COPY dir ./` copies `dir`'s contents   | All Dockerfiles use an explicit destination (`COPY dir ./dir`) - see §8                                   |
| One-shot readiness                      | Compose waits for `db-setup` to exit 0; a failure blocks dependent services, inspect `docker logs`         |
| `default` network name is synthesised   | Declared explicitly so the topology is visible in the compose file                                        |

## 3. DNS

`netram.kulesika.in` is an **A record pointing directly at `51.79.220.41`**, set
**DNS-only (grey cloud)** in Cloudflare.

DNS-only is required, not a preference:

- Cloudflare's proxy does not forward UDP, so CCTV WebRTC playback (port
  `8189/udp`) would break behind the orange cloud.
- With the record proxied, the origin certificate would also have to be a
  Cloudflare origin cert, and SSL/TLS mode set to _Full (strict)_.

## 4. Environment

- `.env.vps` - the **compose substitution** file, gitignored, holds the real
  secrets. Only parameterises the `environment:` blocks in `docker-compose.yml`.
- `.env.vps.example` - committed template, placeholders only. **Every `${VAR}`
  in `docker-compose.yml` has a default or a placeholder in the template;
  generate the four shared secrets with `openssl rand -hex 32` and keep each
  one identical across every service that shares it** (table below).
- Each service's **runtime** environment is declared in the service's
  `environment:` block, not in the env file.

Secrets are generated per host. Each of these must be ≥ 32 characters and must
match across every service that shares it:

| Secret                        | Shared between                                  |
| ----------------------------- | ----------------------------------------------- |
| `NETRAM_DEV_AUTH_SECRET`      | api · workers · realtime (dev-auth JWT signing) |
| `NETRAM_CCTV_STREAM_SECRET`   | api · workers · cctv-gateway (relay tokens)     |
| `NETRAM_CCTV_SERVICE_SECRET`  | api · workers · cctv-gateway (control plane)    |
| `NETRAM_MEDIAMTX_HOOK_SECRET` | api ← mediamtx external auth hook               |

## 5. Demo behaviour (deliberate, and not production-ready)

One behaviour is intentional and must not be mistaken for production design.

**Dev auth provider.** `NETRAM_AUTH_PROVIDER=dev` lets a visitor sign in as any
seeded demo account with no password check. This is a demo affordance, not an
authentication model. Real users require the `supabase` provider.

**No automatic database reset.** `db-setup` runs once per deploy and only:

```
db:migrate → apply pending migrations (forward-only)
db:seed    → insert missing deterministic rows (on-conflict-ignore)
```

It never drops the schema, never truncates, and never overwrites existing rows,
so data created through the app survives deploys. There is no reset loop and
`NETRAM_ALLOW_DB_RESET` is not set in the compose stack. A deliberate reset is
still available to a developer against a local database (`pnpm db:reset`) and
remains guarded against non-local databases.

Every database-reading service waits for `db-setup`, so a fresh volume is never
served empty.

### Seed data

The seed lives in `db/seed/`:

| File                    | Contents                                                                                                                                                                                                                                                                                                |
| ----------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `index.ts`              | Reference data: geography, roles, permissions, authorities, jurisdictions, organisations, programmes, scheme components, finding categories, disclosure policies, users, projects, plus attendance and CCTV simulation setup.                                                                           |
| `ids.ts`                | The `did()` helper. Every id is UUIDv5 over a readable seed key, in one shared namespace.                                                                                                                                                                                                               |
| `project-operations.ts` | Per-project operational history: inspection cycles, observations, findings, evidence, corrective actions, complaints and attachments, funds and releases, expenses and financial documents, risk snapshots, CCTV cameras, oversight video calls, and the offline operations the inspector app replayed. |

Two properties are load-bearing, because the seed must produce the same state
on every environment and another developer must be able to reproduce it:

- **Deterministic.** No `Date.now()`, no randomness, no dependence on Map
  iteration order. Every timestamp is a literal. A fresh reset produces the same
  ids and the same instants, which is what keeps client-generated offline
  operation ids meaningful across restarts.
- **Interconnected.** Findings reference real inspections; corrective actions
  reference those findings; evidence references both; risk snapshots reference
  flags raised against the same inspections. A query for orphans should return
  zero.

**Content is synthetic.** Organisation names follow the official DoSJE social
audit calendar because that calendar is public. Every person, phone number,
email, invoice number, document hash and location is invented, and emails use
the reserved `.dev.netram.in` domain. No real personal information and no real
credentials.

To add project detail, extend the `ProjectSpec` list in
`project-operations.ts` - one entry per project, each carrying its inspection
cycles and finding text. The module expands those into observations, evidence,
corrective actions and risk snapshots. Do not hand-insert derived rows.

Verified per-project depth after a clean `db:setup` (9 projects, 30
inspections, 37 findings, 50 evidence, 34 corrective actions, 29 photos, 13
complaints, 20 risk snapshots, 37 sync operations). `PRJ-PURI-004` is
deliberately empty of operations: it is a `Draft`, and a draft cannot have
inspections, funds or findings.

## 6. Installing the prerequisites

Docker Engine and the Compose v2 plugin both come from Ubuntu's apt repository
on this release (`docker.io` and `docker-compose-v2`). The deploying user must
be able to talk to the daemon, which the `docker` group grants:

```bash
sudo apt install docker.io docker-compose-v2
sudo usermod -aG docker "$(id -un)"   # log out/in (or `newgrp docker`) afterwards
docker compose version                # must print a Compose v2+ version
```

The **host needs no Node toolchain to build or run the stack**: every image
installs pnpm itself via `corepack` inside the Dockerfile, and builds run in
containers. Repo working tree: `git clone` + `git checkout develop` is enough
- `.env.vps` is the only file you must create by hand. (Only the optional
`pnpm verify:runtime:*` scripts at the end of the first-deploy sequence need
a host Node toolchain; nothing before them does.)

### First deploy, end to end

```bash
sudo apt install docker.io docker-compose-v2
git clone <repo-url> netram && cd netram
cp .env.vps.example .env.vps            # then generate the 4 secrets (see §4)
./scripts/install-prune-timer.sh        # six-hourly prune; see §7 Disk
sudo loginctl enable-linger "$(id -un)"        # keeps the timer alive after logout
docker compose -f docker-compose.yml --env-file .env.vps up -d --build   # 10-20 min
docker logs netram-db-setup             # MUST show migrations + seed success
sudo scripts/deploy-nginx.sh you@example.com   # TLS vhost; DNS must be set (§3)
pnpm verify:runtime:web                 # optional; needs a host Node toolchain
```

The stack is started before `deploy-nginx.sh` on purpose: the installer's
preflight checks that the containers are publishing on loopback and warns
when they are not.

## 7. Operating the stack

```bash
# status / logs
docker ps -a
docker logs -f netram-api
docker logs netram-db-setup          # one-shot: MUST show success after deploy

# redeploy after a code change - prefer the scoped deploy below
docker compose -f docker-compose.yml --env-file .env.vps up -d --build

# stop / down
docker compose -f docker-compose.yml --env-file .env.vps down
```

### Redeploying one service

**Scoped deploy (preferred).** `scripts/deploy-scoped.sh` never builds unless
you pass `--build`; a plain run reconciles containers from the images that
already exist, so nothing is rebuilt or accumulated by accident. With `--build`
it rebuilds only the services whose build inputs changed since the last build
(marker: `.freebuff/deploy-ref`, gitignored, advanced only by a build run). Inputs are each service's Dockerfile plus
every `COPY` source in it, parsed at run time. Shared Dockerfiles fan out
(api, workers and db-setup all build `services/api/Dockerfile` and declare the
same `image: netram-api:local`, so the script builds that image once and then
recreates all three from it);
root-level files that images copy (`pnpm-lock.yaml`, ...) and compose/env
changes rebuild everything. Without a valid marker it does one full build,
then records HEAD. Inspect the plan first with `--dry-run`. After any build,
**wait for it to finish completely**, then recreate - the script does this for
you, and recreates only what it built:

```bash
scripts/deploy-scoped.sh --dry-run         # show what --build would rebuild
scripts/deploy-scoped.sh                   # reconcile containers, never build
scripts/deploy-scoped.sh --build           # scoped build + recreate
docker logs netram-db-setup                # if db-setup was recreated: MUST show success
```

Manual equivalent (also how to force a single service).
`up -d --build` does not recreate containers whose image was unchanged by the
last build, so a partial redeploy can silently leave the old image running.
After any build, **wait for it to finish completely**, then recreate
explicitly:

```bash
docker compose -f docker-compose.yml --env-file .env.vps build web   # or: api
docker compose -f docker-compose.yml --env-file .env.vps \
  up -d --no-build --no-deps --force-recreate web

# confirm the running container really is the image you just built
docker inspect netram-web --format '{{.Image}}'
docker images netram-web --format '{{.Id}}'
```

The two IDs must match. Recreating mid-build deploys the _previous_ image.

### Disk: the Docker image store is not self-cleaning

Before anything else, `scripts/deploy-scoped.sh --build` refuses to build when
free space is below `NETRAM_MIN_FREE_DISK_GB` (default 10 GB) on the checkout or
the Docker data root (`docker info --format '{{.DockerRootDir}}'`, normally
`/var/lib/docker`). The check runs before the build starts, because a build that
dies on a full disk leaves partial layers behind and is far more expensive to
recover from than a refused deploy. On a refusal it prints the available space
and the reclaim commands; nothing is deleted automatically.

```bash
NETRAM_MIN_FREE_DISK_GB=20 scripts/deploy-scoped.sh --build   # stricter threshold
```

Each deploy retags the service images onto newly built images, which orphans
the old ones. Nothing garbage-collects them, so the store grew to 507 images /
66GB and a build died with `no space left on device` while `/dev/sda1` was 90%
full.

`services/api/Dockerfile` is built once and used by api, workers and db-setup
(`image: netram-api:local`), so the three roles cost one image instead of
three near-identical ones.

`scripts/deploy-scoped.sh` also prunes dangling images at the end of every
deploy (guarded against a concurrent build), so the image it just superseded is
reclaimed immediately rather than surviving until the next timer run.

A six-hourly prune also runs as a user timer
(`infra/systemd/netram-docker-prune.{service,timer,sh}`, installed by
`scripts/install-prune-timer.sh`):

- dangling images older than 24 h;
- ALL dangling images - same-day build intermediates included - but skipped
  while a build is in flight (an in-flight build's untagged layers must not be
  pruned; the next run reclaims them);
- build cache older than 24 h (`docker builder prune --filter until=24h`);
- stopped netram containers older than 24 h (one-shot `db-setup` runs) -
  Docker's `container prune` has no age filter, so the script inspects
  `FinishedAt` itself.

It is deliberately conservative:

- every image prune is dangling-only (no `--all`), so it never removes an
  image a running container references;
- the same-day pass is build-guarded (deploy build lock plus a
  process/containerd check); the 24 h passes are age-gated;
- the timer runs as the deploying user, who must be in the `docker` group.

It needs lingering, or it stops when the user logs out:

```bash
sudo loginctl enable-linger "$(id -un)"
```

Manual equivalent, if the timer is not installed:

```bash
docker image prune -f                      # same-day + older dangling; ONLY with no build running
docker image prune -f --filter until=24h   # conservative subset (yesterday's scope)
```

## 8. Repository changes made for this deployment

| Change                                                                  | Reason                                                                                       |
| ----------------------------------------------------------------------- | -------------------------------------------------------------------------------------------- |
| Caddy service removed from `docker-compose.yml`; `infra/caddy/` deleted | `:80/:443` held by host nginx; two TLS terminators cannot share a port                       |
| `web` published on `127.0.0.1:3100`, `realtime` on `127.0.0.1:3202`     | give the host nginx something to proxy to (host ports 3000/4000 are taken by another tenant) |
| `networks.default` declared explicitly                                  | makes the implicit default network visible in the compose file                               |
| `db-setup` one-shot service added; api/workers/realtime wait on it      | a fresh volume gets the schema + seed up front, without any automatic reset                  |
| All four Dockerfiles use explicit COPY destinations                     | `COPY dir ./` copies the directory's contents and breaks the pnpm workspace layout           |
| `infra/nginx/` + `scripts/deploy-nginx.sh`                              | edge configuration and its idempotent installer                                              |
| `infra/systemd/` + `scripts/install-prune-timer.sh`                     | six-hourly prune (dangling images, build cache, stale one-shot containers); the Docker image store otherwise fills the disk               |
| `scripts/deploy-scoped.sh`                                             | redeploy: reconcile containers without building; `--build` rebuilds only services whose build inputs changed, then prunes the images it superseded |

## 9. Troubleshooting

**`netram.kulesika.in` does not resolve** - the Cloudflare A record is missing
or still proxied. `dig +short netram.kulesika.in` must return `51.79.220.41`.

**502 from nginx** - the web container is not publishing.
`ss -tln | grep 3100`. If empty, the stack is down or the published port in
`.env.vps` changed without re-running `up -d`.

**Certificate fails to issue** - ACME needs DNS pointing here _and_ `:80`
reachable from the internet. `sudo certbot certonly --webroot -w /var/www/certbot
-d netram.kulesika.in` shows the reason. Note the OVH edge firewall, if
enabled, must allow `:80`, `:443` and `:8189` (udp and tcp).

**CCTV video will not play** - check `:8189/udp` is open in the edge firewall
and that DNS is DNS-only. A proxied DNS record silently breaks WebRTC.

**Build fails with `no space left on device`** - the Docker image store. Check
`docker system df`. The post-deploy prune and the six-hourly timer should
prevent this; if the timer is not installed, `docker image prune -f` can free
tens of GB
immediately - but verify no build is running first (`ps aux | grep -E '[d]ocker (compose )?build'`):
without the 24h filter it also prunes an in-flight build's intermediate
layers. Note that same-day debris (today's dangling images) survives
`--filter until=24h`; only the unfiltered prune reclaims it.
