# STEAMINC — VPS deploy runbook (sapper, behind Coolify's Traefik, images from GHCR)

Flow: push to `main` → CI tests, builds, smoke-tests and pushes
`ghcr.io/aravindshajan6/steaminc:{latest,sha-<short>}` → on the VPS: `git pull` + `./deploy.sh`.
**Nothing is ever built on the VPS.**

## Shape, and why

One container, `steaminc`, on the shared `coolify` network, routed by Traefik labels.
Node serves both the UI and the API, so the nginx container from `docker-compose.yml` is
gone: Traefik already does TLS, routing and gzip, and a second proxy would only cost RAM.
A bare systemd service (no container) was considered and rejected. It would mean
installing Node on the host and hand-writing a Traefik file-provider route under
`/data/coolify`, which the ground rules forbid touching. It would also give up the
pull-a-tagged-image rollback, all to save roughly 15 MB.

Measured locally against a real `traefik:v3.6`, set up like Coolify's (entrypoints `http`/`https`,
`exposedbydefault=false`, network `coolify`) and fed the live TMDB catalog:

| | |
|---|---|
| Image size | 243 MB (node:22-alpine, npm stripped, 8.8 MB of deps) |
| Memory, idle → after ~450 real requests | 15 → 28 MiB cgroup usage (~85 MB process RSS), cap 192 MiB |
| Compression | `app.js` 57 KB → 19 KB over the wire |
| Redeploy outage | ~4 s of 404s while the new container turns healthy |
| HTTP → HTTPS | 301 (permanent); session cookie gets `Secure` automatically |

What this stack does to the rest of the box (please check before the first deploy):
- It joins `coolify` and claims the DNS name `steaminc` there, nothing generic.
- It uses the Traefik router, service and middleware names `steaminc`, `steaminc-http`,
  `steaminc-https`, `steaminc-compress` and `steaminc-hsts`.
- It is hard-capped at 192 MiB, no swap, and 0.5 CPU.
- It publishes no ports and never touches `/data/coolify`.
- `deploy.sh` prunes dangling images only.

────────────────────────────────────────────────────────────────────────────
## STEP 0 — DNS (LOCAL, before anything else)
────────────────────────────────────────────────────────────────────────────
Create an A record `steaminc.sapper.top -> <VPS IP>` (on the VPS: `curl -4 ifconfig.me`).
Verify before deploying, because failed ACME challenges count against Let's Encrypt limits:

    dig +short steaminc.sapper.top        # must print the VPS IP

Using a different hostname? Set it as `STEAMINC_HOST` in step 2. It is the only place it lives.

────────────────────────────────────────────────────────────────────────────
## STEP 1 — publish the first image (LOCAL)
────────────────────────────────────────────────────────────────────────────
1. Push to `main`. The **CI → "Build, smoke-test and push image to GHCR"** job runs after the
   unit tests and syntax check pass (~2 min). Check the Actions tab.
2. **One time only:** GHCR creates new packages as *private*. Make it public so the VPS can pull
   without credentials:
   github.com/users/aravindshajan6/packages/container/steaminc/settings → Danger Zone →
   Change visibility → Public.
   (Or keep it private and on the VPS run `docker login ghcr.io -u aravindshajan6` with a
   classic PAT that has only `read:packages`.)

────────────────────────────────────────────────────────────────────────────
## STEP 2 — first-time server setup (ON THE VPS, inside `tmux new -s deploy`)
────────────────────────────────────────────────────────────────────────────
Pre-flight. These only read state, and each one guards against breaking a neighbour:

    docker network inspect coolify >/dev/null && echo "coolify network ok"
    docker ps -a --format '{{.Names}}' | grep -x steaminc || echo "name 'steaminc' is free"
    docker ps --format '{{.Labels}}' | grep -o 'routers\.steaminc[a-z-]*' || echo "router names are free"
    docker pull ghcr.io/aravindshajan6/steaminc:latest    # proves GHCR access (step 1.2)
    free -h

Then:

    git clone https://github.com/aravindshajan6/steaminc /opt/steaminc
    cd /opt/steaminc
    cp .env.production.example .env && chmod 600 .env
    nano .env      # STEAMINC_HOST, TMDB_API_KEY, and choose the account storage (below)

**Account storage.** Choose one:
- `MONGODB_URI` empty stores accounts in a JSON file on the `steaminc-prod-state` volume.
  The VPS disk is persistent, so it survives restarts and redeploys, and it costs nothing.
- `MONGODB_URI` set to the same Atlas URI as the Render deploy keeps every existing account.
  Add the VPS IP under Atlas → Network Access, or the container fails at boot with a clear
  "storage (mongodb) failed to start" error.

Put only STEAMINC's variables in this `.env`. Compose passes the app exactly the variables
listed in `compose.prod.yml`, but the file is still a secret at rest.

────────────────────────────────────────────────────────────────────────────
## STEP 3 — deploy (ON THE VPS)
────────────────────────────────────────────────────────────────────────────
    cd /opt/steaminc && ./deploy.sh

This pulls the image, recreates the container, waits for Docker to report it healthy (Traefik
routes nothing until then), prunes dangling images, prints memory, then curls
`https://$STEAMINC_HOST/api/health` itself.

────────────────────────────────────────────────────────────────────────────
## STEP 4 — verify (ON THE VPS)
────────────────────────────────────────────────────────────────────────────
    docker logs steaminc | head -5          # "LIVE — TMDB via v3 api key" and "storage: file|mongodb"
    docker logs coolify-proxy 2>&1 | grep -i steaminc | grep -iE 'acme|certificate|error'
    curl -sSI https://steaminc.sapper.top/api/health | head -3                    # 200
    curl -s -o /dev/null -w '%{http_code}\n' http://steaminc.sapper.top           # 301
    docker stats --no-stream steaminc

The first certificate takes 10-30 s. When it fails, the cause is DNS about 95% of the time.

**Triage:**

| Symptom | Meaning | Check |
|---|---|---|
| **404** from Traefik | No router matched, or the container is not healthy (Traefik skips it) | `docker ps` shows `(healthy)`? `STEAMINC_HOST` spelled right? Container on `coolify`? |
| **502** | Router matched but Traefik cannot reach the app | Container restarting (`docker logs steaminc`)? Port label still `5173`? |
| Cert errors in `coolify-proxy` logs | Let's Encrypt cannot reach port 80 for this name | `dig` result, cloud firewall on 80 |
| Container exits at boot | Storage misconfigured | Atlas IP allowlist, or unset `MONGODB_URI` |
| Only placeholder titles | No TMDB key reached the app | `TMDB_API_KEY` in `/opt/steaminc/.env`, then `./deploy.sh` |

────────────────────────────────────────────────────────────────────────────
## STEP 5 — updates and rollback
────────────────────────────────────────────────────────────────────────────
    Update   (LOCAL): push to main -> wait for the CI publish job
    Update   (VPS):   cd /opt/steaminc && git pull --ff-only && ./deploy.sh
    Rollback (VPS):   ./deploy.sh sha-<short>     # any earlier build, listed on the package page

`git pull` only brings `compose.prod.yml` and `deploy.sh` up to date. The code arrives in the image.

────────────────────────────────────────────────────────────────────────────
## Notes
────────────────────────────────────────────────────────────────────────────
- Never `docker compose -f compose.prod.yml down -v`. `-v` deletes `steaminc-prod-state`, and
  with it every file-stored account.
- File-store backup:
  `docker cp steaminc:/app/state/accounts.json /opt/steaminc/backup-accounts-$(date +%F).json`
- Login throttling trusts the first `X-Forwarded-For` entry. That is correct here because
  Traefik replaces a client-supplied `X-Forwarded-For` (measured on this box for mocker).
  Re-check this if a CDN or a second proxy is ever put in front.
- Once the VPS is serving, the Render service is redundant. If both point at the same Atlas
  database they share accounts, so shutting Render down loses nothing.
