#!/usr/bin/env bash
# Deploy STEAMINC on the VPS. PULLS the image from GHCR — never builds. Run from /opt/steaminc.
#
#   ./deploy.sh                       # deploy :latest
#   ./deploy.sh sha-abc1234           # deploy (or roll back to) a specific CI build
set -euo pipefail

cd "$(dirname "$0")"
COMPOSE="docker compose -f compose.prod.yml"
TAG="${1:-latest}"

if [[ ! -f .env ]]; then
  echo "no .env beside compose.prod.yml — cp .env.production.example .env and fill it in" >&2
  exit 1
fi
# Read, never `source`: a Mongo URI full of & and ? is not valid shell.
HOST=$(grep -E '^STEAMINC_HOST=' .env | tail -1 | cut -d= -f2- | tr -d '"'"'"' ')
if [[ -z "$HOST" ]]; then
  echo "STEAMINC_HOST is empty in .env" >&2
  exit 1
fi
if ! docker network inspect coolify >/dev/null 2>&1; then
  echo "the 'coolify' network does not exist — is Coolify's proxy running on this host?" >&2
  exit 1
fi

export STEAMINC_IMAGE="ghcr.io/aravindshajan6/steaminc:${TAG}"
echo "==> deploying ${STEAMINC_IMAGE}  ->  https://${HOST}"

echo "==> pulling"
$COMPOSE pull

echo "==> starting"
$COMPOSE up -d --remove-orphans

echo "==> waiting for health"
# Ask the daemon, not the app: Traefik only routes to a container Docker calls healthy,
# so this is the exact signal that decides whether the site is up.
deadline=$(( SECONDS + 120 ))
status=starting
while (( SECONDS < deadline )); do
  status=$(docker inspect -f '{{.State.Health.Status}}' steaminc 2>/dev/null || echo missing)
  [[ "$status" == "healthy" ]] && break
  sleep 2
done
if [[ "$status" != "healthy" ]]; then
  echo "!! not healthy within 120s (status: ${status}) — recent logs:" >&2
  $COMPOSE ps
  $COMPOSE logs --tail 40 steaminc
  exit 1
fi
echo "    healthy"

echo "==> pruning dangling images only"
# Dangling-only on purpose: `docker system prune -a` would delete other apps' images and
# the older tags that ./deploy.sh sha-<short> rolls back to.
docker image prune -f >/dev/null

echo
$COMPOSE ps
echo
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' steaminc
echo
free -h | head -2
echo
echo "==> external check"
curl -sS -o /dev/null -w "    https://${HOST}/api/health -> %{http_code}\n" --max-time 20 \
  "https://${HOST}/api/health" \
  || echo "    (not answering yet; the first certificate takes 10-30s to issue)"
