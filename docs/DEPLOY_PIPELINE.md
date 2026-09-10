# Deploy pipeline — every app on the sapper VPS

The shared workflow for all apps on the box (valodex, sportscast, auctioneer, mocker,
steaminc, and anything new). Read this and `DEPLOY_NOTES.md` before writing deployment
files for a new project.

Reference implementations to copy from, all public:
- `aravindshajan6/steaminc`: single container. See `Dockerfile`, `compose.prod.yml`,
  `deploy.sh` and `.github/workflows/ci.yml`. It has the stale-socket check and the
  smoke-test-before-push job.
- `aravindshajan6/mocker.ai`: multi-container with a private Postgres. See
  `compose.prod.yml`, `deploy.sh` and `.github/workflows/build.yml`.

---

## The flow

```
 LOCAL                     GITHUB ACTIONS                          TELEGRAM                          VPS
 git push main  ──►  test ─► build image ─► push to GHCR  ──►  "🚀 app sha-abc1234     ✅ Deploy   deploy bot runs
                             (never on the VPS)  :latest        built — deploy?"   ──►  → YES  ──►  /opt/<app>/deploy.sh sha-abc1234
                                                 :sha-abc1234   [✅ Deploy][✖ Skip]     (90 s)          │
                                                                                                        │
                                   Coolify's Traefik picks the new container up by its labels ◄─────────┘
                                   and issues the Let's Encrypt certificate itself
```

**A build is never a deploy.** The workflow ends as soon as the message is sent; the image
waits in GHCR, and the running version is untouched until you approve in Telegram.

### What each piece does, and does not do

| Piece | Does | Does not |
|---|---|---|
| **GitHub Actions** | Builds the image on a 16 GB runner, pushes it to GHCR with `latest` + `sha-<short>` tags, sends the Telegram approval request | Touch the VPS. The workflow finishes right after the message |
| **GHCR** | Stores every build. Images from public repos come out public, so the VPS pulls without logging in | Hold secrets. There are none in the image; they come from `/opt/<app>/.env` at runtime |
| **Deploy bot (VPS)** | Holds the ✅ tap, asks for a YES within 90 s, runs `/opt/<app>/deploy.sh <sha>`, reports ✅/⚠️, keeps history in `/root/monitor/deploy-history/<app>.log`, offers `/deploy` and `/rollback` | Build anything, or deploy without two deliberate taps |
| **deploy.sh (VPS)** | Pulls the given tag, checks Traefik can see Docker, recreates the container, waits for health, prunes dangling images only; its exit code is what the bot reports | Build. A build on the VPS can OOM the box and take the other apps down |
| **Coolify's Traefik** | Routes `https://<app>.sapper.top` to the container by its labels, redirects http → https, issues and renews certificates | Get configured by us. It is Coolify's: never edit `/data/coolify` |

---

## Telegram approval — how it works

| Your action | What happens |
|---|---|
| ✖ Skip / ignore | Old version keeps running; the new image is parked in GHCR for later |
| ✅ Deploy → **YES** (within 90 s) | The bot runs `/opt/<app>/deploy.sh sha-<short>`: pull that exact build, recreate, health-check, record it for `/rollback`, report ✅ or ⚠️ |
| ✅ Deploy → Cancel / timeout | Nothing; the old version stays |

Declined builds are not lost: `/deploy` ships any build later, and `/rollback` picks from
deploy history. The manual path always works too: `cd /opt/<app> && ./deploy.sh sha-<short>`.

### What a new app needs to plug into the bot
1. The CI `notify` step in the **exact** format below. The button's `callback_data` must be
   `dep:<app>:sha-<short>`, where `<app>` is the name the bot deploys under.
2. `TG_TOKEN` and `TG_CHAT` secrets on the new repo (checklist step 2).
3. `/opt/<app>/deploy.sh` that accepts `sha-<short>` as its first argument and **exits non-zero
   on failure**, because that is how the bot tells ✅ from ⚠️.
4. **Register the app in the bot.** It keeps hard-coded lists in `/root/monitor/tgbot.py`.
   Add the app to all three, then run `systemctl restart tgbot`, which restarts only the bot:
   ```python
   APPS = [..., "<app>"]
   APP_CONTAINERS = {..., "<app>": ["<app>"]}            # plus "<app>-db" etc. if it has more containers
   SITES = {..., "<app>": "https://<app>.sapper.top"}     # a page that renders: /shot screenshots it
   ```
   This lights up `/deploy <app>`, `/rollback <app>`, `/restart <app>`, `/health` and
   `/shot <app>`. **It is mandatory:** the ✅ button goes through the same `/deploy` path,
   which rejects any app not in `APPS` (`tgbot.py` ~line 228). An unregistered app's ✅
   deploys nothing and only replies with a usage string. Do it before the first push that
   sends a message. `SITES` feeds `/shot` (a screenshot) as well as `/health`, so point it
   at a page that renders, not a JSON health endpoint.
5. **Deploy history is the bot's job; `deploy.sh` must NOT write it.** After every deploy
   through `/deploy` or ✅, the bot's `hist_record(app, tag)` appends `<unix_epoch> <tag>`
   (e.g. `1788980628 sha-ecf0ed2`) to `/root/monitor/deploy-history/<app>.log`, which
   `/rollback` reads. A `deploy.sh` that also wrote it would double every entry.

---

## New project checklist

### 1. Files in the repo
| File | Purpose | Must have |
|---|---|---|
| `Dockerfile` | Production image | Multi-stage, slim/alpine, non-root `USER`, `HEALTHCHECK` with `--start-interval=2s` |
| `.dockerignore` | Keep junk and secrets out of the build | `.git`, `node_modules`, `.env*`, tests, docs |
| `.github/workflows/<name>.yml` | Build, push, notify | See [CI template](#ci-template) |
| `compose.prod.yml` | What runs on the VPS | `image:` (never `build:`), Traefik labels, `mem_limit`, no `ports:` |
| `deploy.sh` | Pull, check, up, wait, prune | Pull-only, stale-socket check, health wait |
| `.env.production.example` | Every runtime variable documented | No real values. If `.gitignore` has `.env.*`, add `!.env.production.example` |

### 2. GitHub repo secrets
Secrets are **per repository**. A new repo starts with none, and a missing `TG_TOKEN` is
exactly why a new app sends no message.

    gh secret set TG_TOKEN -R aravindshajan6/<repo>     # paste the bot token when prompted
    gh secret set TG_CHAT  -R aravindshajan6/<repo>     # paste your chat id

These are the same values as the other repos. GitHub never shows them again, so keep the
originals in a password manager. `GITHUB_TOKEN` (for pushing to GHCR) is automatic.

### 3. DNS
Nothing to do for `<app>.sapper.top`: `*.sapper.top` is a wildcard pointing at the VPS.
Only a different domain needs an A record, created and verified with `dig +short` before
the first deploy. Failed ACME challenges count against Let's Encrypt rate limits.

> **Order matters:** the first deploy pulls from GHCR, so CI must have built the image
> once (step 4) before `./deploy.sh` can succeed (step 5). Register the app in the bot
> (`APPS`, `APP_CONTAINERS`, `SITES`) before tapping ✅ on its first message. Unregistered,
> the ✅ button deploys nothing.
>
> **Keep `compose.prod.yml` and `deploy.sh` in the repo**, as mocker and steaminc do, not
> hand-copied into `/opt/<app>` only, as valodex does. Then they are versioned, a
> `git pull` updates them, and a fix such as the stale-socket guard reaches every server
> copy instead of being hand-applied to each. In GitHub Actions YAML, never put `${{ … }}`
> inside a one-line `{ … }` mapping; it does not parse. Use indented multi-line `with:` blocks.

### 4. First image (LOCAL)
Push to `main` and watch the Actions tab. When the Telegram message arrives, the image is
on GHCR. For a **private** repo the package is private too, so log the VPS in once with a
classic PAT that has only `read:packages`:
`echo <PAT> | docker login ghcr.io -u aravindshajan6 --password-stdin`.

### 5. First deploy (ON THE VPS)
The VPS shell is **zsh**. Paste *only* commands, never terminal output mixed in: zsh
tries to run lines like `==> …` or `(149/149)` and aborts. Type `bash` first when in doubt.

Pre-flight (read-only):

    docker network inspect coolify >/dev/null && echo "coolify network ok"
    docker ps -a --format '{{.Names}}' | grep -x <app> || echo "name '<app>' is free"
    docker ps -a --format '{{.Labels}}' | grep -o 'routers\.<app>[a-z-]*' || echo "router names are free"
    [ "$(stat -c %i /var/run/docker.sock)" = "$(docker exec coolify-proxy stat -c %i /var/run/docker.sock)" ] \
      && echo "traefik sees docker" || echo "STALE SOCKET — see troubleshooting"
    docker pull ghcr.io/aravindshajan6/<app>:latest
    free -h

Then:

    git clone https://github.com/aravindshajan6/<repo> /opt/<app>
    cd /opt/<app>
    cp .env.production.example .env && chmod 600 .env && nano .env
    ./deploy.sh

Verify:

    docker logs <app> | head
    curl -sSI https://<app>.sapper.top | head -3                       # a real (not -k) 200/3xx
    curl -s -o /dev/null -w '%{http_code}\n' http://<app>.sapper.top   # 301

The first certificate takes 10-30 s. Until then, curl reports `self-signed certificate`,
which is Traefik's default certificate, not an error.

### 6. Every update after that
    LOCAL:     git push                          -> Telegram: "🚀 <app> sha-… built — deploy?"
    TELEGRAM:  ✅ Deploy -> YES                   -> bot runs /opt/<app>/deploy.sh sha-…
    Rollback:  /rollback in the bot, or on the VPS: ./deploy.sh sha-<short>

The bot deploys the *image*. When `compose.prod.yml` or `deploy.sh` themselves change,
also run `cd /opt/<app> && git pull --ff-only` on the VPS (before approving), or the bot
runs the old script.

---

## Rules learned on this box (and why)

| Rule | Why |
|---|---|
| Never build on the VPS | `next build` peaks at ~1.6 GB against ~2 GB free; `mem_limit` does not constrain a build, and the OOM killer may pick another app |
| No `ports:` in compose | Traefik reaches the app over the `coolify` network. Publishing ports exposes the app directly and can collide with 80/443 |
| `traefik.enable=true` | This Traefik has `exposedbydefault=false`. Without it, no route |
| `traefik.docker.network=coolify` | Required when a container is on more than one network, or Traefik may dial the wrong one |
| Prefix every router, service and middleware name with the app name | They are global across every app on this Traefik; `http`/`https`/`app` would collide |
| Prefixed service names and `container_name` | Compose publishes the service name as DNS on every network it joins; `backend` or `db` would shadow a neighbour on `coolify` |
| Keep the `http` router (the redirect-only one) | Let's Encrypt HTTP-01 answers on port 80; removing it breaks issuance and renewal |
| Healthcheck in the **image** only, never in compose | A compose healthcheck overrides the image's and they drift. An unhealthy container is silently skipped by Traefik (a 404, not a 502) |
| `HEALTHCHECK --start-interval=2s` | Traefik routes nothing until "healthy"; a 30 s first probe is 30 s of 404 on every deploy (measured: ~4 s with it) |
| `mem_limit` = `memswap_limit`, plus `NODE_OPTIONS=--max-old-space-size` below the limit | Hard ceiling. Node sizes its heap from host RAM, not the cgroup, and would get killed instead of collecting garbage |
| Name volumes explicitly (`name: <app>-prod-...`) | Derived names collide with the dev stack's volume |
| `${VAR}` in compose comes from `.env` **beside the compose file** | `env_file:` injects into the container but does not satisfy `${VAR}` interpolation |
| Prefer an explicit `environment:` list over `env_file: .env` | The container gets only what it reads, not every line in the file |
| Prune dangling images only | `docker system prune -a` deletes other apps' images and the tags rollbacks use |
| Trust exactly one `X-Forwarded-For` hop | Traefik **replaces** a client-supplied XFF (measured), so the first entry is the real client. Re-measure if a CDN or second proxy is added |
| Public GHCR images are fine | They contain only code already in the public repo; secrets arrive at runtime |

---

## Troubleshooting

| Symptom | Meaning | Fix |
|---|---|---|
| **New app 404/503 while every other site works**, `docker logs coolify-proxy` says `Cannot connect to the Docker daemon` | **Stale Docker socket.** dockerd restarted under `live-restore=true`; the proxy kept running with the dead socket file, so Traefik sees no container changes. Old sites keep working on the last config. Seen 2026-09-09 → 09-10 | `docker restart coolify-proxy` (every site blips ~5 s). The steaminc `deploy.sh` detects this and refuses to deploy |
| **404** on http, **503 `no available server`** on https | No router for this hostname. This is the catch-all any unknown `*.sapper.top` gets | Container healthy? Labels right? Stale socket (above)? |
| **502** | Router matched but Traefik cannot reach the container | Container restarting? `loadbalancer.server.port` = the port inside the container? App binds `0.0.0.0`? |
| `self-signed certificate` / `TRAEFIK DEFAULT CERT` | No certificate yet: either issuance is in progress (10-30 s) or no router exists | If it persists, it is one of the rows above; certificates only get requested for loaded routers |
| Container exits at boot | Missing or bad env (e.g. an Atlas URI without the VPS IP allowed) | `docker logs <app>` |
| Traefik routes to a dead address after a redeploy | Stale socket: Traefik still has the old container's IP | Restart the proxy, as in the first row |

Why the stale socket happens: the proxy bind-mounts `/var/run/docker.sock` as a *file*, so
it holds that file's inode. A dockerd restart creates a new socket file, and with
`live-restore` the proxy is never restarted to pick it up. Any `systemctl restart docker`,
Docker upgrade, or Coolify maintenance that restarts Docker repeats it. Check with:

    ls -li /var/run/docker.sock; docker exec coolify-proxy ls -li /var/run/docker.sock   # inodes must match

---

## Templates

### CI template
The generic build-and-push, plus the notify step. steaminc's `ci.yml` additionally runs unit
tests first and smoke-tests the exact image before pushing, which is worth copying.

```yaml
name: build
on:
  push:
    branches: [main]
  workflow_dispatch:

jobs:
  build:
    runs-on: ubuntu-latest
    permissions:
      contents: read
      packages: write          # lets GITHUB_TOKEN push to GHCR
    steps:
      - uses: actions/checkout@v4
      - uses: docker/setup-buildx-action@v3
      - uses: docker/login-action@v3
        with:
          registry: ghcr.io
          username: ${{ github.actor }}
          password: ${{ secrets.GITHUB_TOKEN }}
      - id: meta
        uses: docker/metadata-action@v5
        with:
          images: ghcr.io/${{ github.repository_owner }}/<app>
          tags: |
            type=raw,value=latest
            type=sha,format=short,prefix=sha-
      - uses: docker/build-push-action@v6
        with:
          context: .
          push: true
          platforms: linux/amd64          # the VPS is x86_64
          tags: ${{ steps.meta.outputs.tags }}
          labels: ${{ steps.meta.outputs.labels }}
          cache-from: type=gha
          cache-to: type=gha,mode=max

  notify:
    needs: build
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-latest
    steps:
      - name: Ask to deploy (Telegram)
        env:                                  # via env, never inlined into the script
          TG_TOKEN: ${{ secrets.TG_TOKEN }}
          TG_CHAT: ${{ secrets.TG_CHAT }}
        run: |
          if [ -z "$TG_TOKEN" ] || [ -z "$TG_CHAT" ]; then
            echo "TG_TOKEN/TG_CHAT not set on this repo — no approval request sent"; exit 1
          fi
          SHA="sha-$(echo "$GITHUB_SHA" | cut -c1-7)"
          # callback_data is what the deploy bot parses: dep:<app>:<tag>. Keep it exact.
          curl -sf "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
            --data-urlencode "chat_id=${TG_CHAT}" \
            --data-urlencode "text=🚀 <app> ${SHA} built - deploy to production?" \
            --data-urlencode "reply_markup={\"inline_keyboard\":[[{\"text\":\"✅ Deploy\",\"callback_data\":\"dep:<app>:${SHA}\"},{\"text\":\"✖ Skip\",\"callback_data\":\"cn\"}]]}" >/dev/null
```

The message and buttons match mocker/valodex/auctioneer exactly. Two differences, both
deliberate:
- The secrets go through `env:`, so they are never pasted into the script.
- The step **fails** when the secrets are missing or Telegram rejects the call (`curl -sf`).
  The older repos use `curl -s`, which passes silently whatever happens, so a missing
  secret just means no message and no clue why.

### compose.prod.yml — the Traefik part
```yaml
name: <app>
networks:
  coolify:
    external: true
services:
  <app>:
    image: ${APP_IMAGE:-ghcr.io/aravindshajan6/<app>:latest}
    container_name: <app>
    restart: unless-stopped
    networks: [coolify]
    mem_limit: 256m
    memswap_limit: 256m
    labels:
      - traefik.enable=true
      - traefik.docker.network=coolify
      - traefik.http.routers.<app>.rule=Host(`<app>.sapper.top`)
      - traefik.http.routers.<app>.entrypoints=https
      - traefik.http.routers.<app>.tls=true
      - traefik.http.routers.<app>.tls.certresolver=letsencrypt
      - traefik.http.services.<app>.loadbalancer.server.port=<port inside the container>
      - traefik.http.routers.<app>-http.rule=Host(`<app>.sapper.top`)
      - traefik.http.routers.<app>-http.entrypoints=http
      - traefik.http.routers.<app>-http.middlewares=<app>-https
      - traefik.http.middlewares.<app>-https.redirectscheme.scheme=https
      - traefik.http.middlewares.<app>-https.redirectscheme.permanent=true
```

### deploy.sh — the part every app needs
Copy steaminc's `deploy.sh` whole and change the names. The piece older scripts lack is
the stale-socket guard, which must run **before** `up`:

```bash
host_sock=$(stat -c %i /var/run/docker.sock 2>/dev/null || true)
proxy_sock=$(docker exec coolify-proxy stat -c %i /var/run/docker.sock 2>/dev/null || true)
if [[ -n "$host_sock" && -n "$proxy_sock" && "$host_sock" != "$proxy_sock" ]]; then
  echo "!! coolify-proxy has a stale Docker socket — run: docker restart coolify-proxy" >&2
  exit 1
fi
```
