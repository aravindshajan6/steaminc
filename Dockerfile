# Single-service image: node serves the UI and the API from one process, one port.
#
# This is what ships to production. It is built by GitHub Actions and pushed to
# ghcr.io/aravindshajan6/steaminc; the VPS only ever pulls it (see compose.prod.yml and
# docs/DEPLOY_STEAMINC.md). It is also what Render/Fly run.
#
# Why one container and not the nginx + node split in docker-compose.yml: in front of
# this there is always another proxy (Coolify's Traefik on the VPS, Render's edge on
# Render) that already does TLS, routing and compression. A second proxy would cost a
# container's worth of RAM and add nothing. Node sets the security headers itself.
#
# Local/dev  -> docker compose up      (nginx + node, backend unpublished)
# Production -> this file              (one container, one port)

# ---- deps: resolve the one optional dependency from the lockfile -----------------
FROM node:22-alpine AS deps
WORKDIR /app/backend
COPY backend/package.json backend/package-lock.json ./
# The mongodb driver — needed whenever MONGODB_URI is set. `npm ci` installs exactly
# what the lockfile says, so an image built today and one built next month match.
RUN npm ci --omit=dev --no-audit --no-fund

# ---- runtime ----------------------------------------------------------------------
FROM node:22-alpine

# Pick up Alpine security fixes (busybox, openssl, musl, zlib) newer than the base image.
RUN apk upgrade --no-cache

# The runtime never installs anything, so the package managers are dead weight in the
# final image (~20 MB) and one more thing to patch. The deps stage above keeps them.
RUN rm -rf /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/corepack \
           /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack \
           /opt/yarn-* /usr/local/bin/yarn /usr/local/bin/yarnpkg

ENV NODE_ENV=production \
    DATA_DIR=/app/state \
    PORT=5173

WORKDIR /app

# Backend resolves the UI at ../frontend/public relative to itself, so the two
# directories must keep their relative positions inside the image.
COPY --from=deps /app/backend/node_modules ./backend/node_modules
COPY backend/package.json ./backend/
COPY backend/server.js backend/archive.js backend/auth.js backend/store.js backend/mongo-store.js ./backend/
COPY backend/data/demo.json ./backend/data/
COPY frontend/public ./frontend/public

# File-store accounts live here when MONGODB_URI is unset. On the VPS this is a named
# volume; on Render's free plan it is ephemeral (see the README before relying on it).
RUN mkdir -p /app/state && chown -R node:node /app/state

USER node
EXPOSE 5173

# Traefik routes nothing to a container until it reports healthy, so a slow first probe
# is a slow deploy. --start-interval probes every 2s during the start period (Docker
# 25+; older engines ignore it and fall back to --interval).
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --start-interval=2s --retries=3 \
  CMD node -e "fetch('http://127.0.0.1:'+process.env.PORT+'/api/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"

CMD ["node", "backend/server.js"]
