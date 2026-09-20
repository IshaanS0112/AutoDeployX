#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Measure the image size the optimisation actually bought.
#
# "Reduced image size by X%" is only worth saying on a resume if you measured
# it. This builds the service repo's ORIGINAL Dockerfile and this project's
# optimised one from the same source tree and prints both.
#
#   ./scripts/measure-image-size.sh ../FinSight-360 finsight
#
# Writes a markdown table to docs/image-size-report.md.
# ---------------------------------------------------------------------------
set -euo pipefail

SERVICE_REPO="${1:?usage: measure-image-size.sh <path-to-service-repo> <service-key>}"
SERVICE_KEY="${2:?usage: measure-image-size.sh <path-to-service-repo> <service-key>}"
PIPELINE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SERVICE_REPO="$(cd "$SERVICE_REPO" && pwd)"

command -v docker >/dev/null || { echo "docker not running" >&2; exit 1; }

size_mb() {
  docker image inspect "$1" --format '{{.Size}}' 2>/dev/null \
    | awk '{printf "%.0f", $1/1048576}'
}
layers() { docker history --no-trunc --format '{{.Size}}' "$1" 2>/dev/null | wc -l | tr -d ' '; }

echo "==> Building BASELINE (the service repo's own backend/Dockerfile)"
docker build -q -t "measure/${SERVICE_KEY}-api:baseline" \
  -f "${SERVICE_REPO}/backend/Dockerfile" "${SERVICE_REPO}/backend" >/dev/null

echo "==> Building OPTIMISED (docker/Dockerfile.api, multi-stage)"
cp "${PIPELINE_DIR}/docker/dockerignore.service" "${SERVICE_REPO}/.dockerignore"
docker build -q -t "measure/${SERVICE_KEY}-api:optimised" \
  -f "${PIPELINE_DIR}/docker/Dockerfile.api" \
  --build-arg "GIT_SHA=measure" --build-arg "SERVICE_NAME=${SERVICE_KEY}" \
  "${SERVICE_REPO}" >/dev/null

echo "==> Building frontend"
docker build -q -t "measure/${SERVICE_KEY}-web:baseline" \
  -f "${SERVICE_REPO}/frontend/Dockerfile" "${SERVICE_REPO}/frontend" >/dev/null
docker build -q -t "measure/${SERVICE_KEY}-web:optimised" \
  -f "${PIPELINE_DIR}/docker/Dockerfile.frontend" \
  --build-arg "GIT_SHA=measure" "${SERVICE_REPO}" >/dev/null

api_before=$(size_mb "measure/${SERVICE_KEY}-api:baseline")
api_after=$(size_mb "measure/${SERVICE_KEY}-api:optimised")
web_before=$(size_mb "measure/${SERVICE_KEY}-web:baseline")
web_after=$(size_mb "measure/${SERVICE_KEY}-web:optimised")

pct() { awk -v b="$1" -v a="$2" 'BEGIN{ if (b==0) print "n/a"; else printf "%.1f%%", (b-a)*100/b }'; }

cat <<EOF

  service            ${SERVICE_KEY}
  api  baseline      ${api_before} MB   (${SERVICE_REPO}/backend/Dockerfile, single stage)
  api  optimised     ${api_after} MB   (docker/Dockerfile.api, multi-stage)
  api  reduction     $(pct "$api_before" "$api_after")
  web  baseline      ${web_before} MB
  web  optimised     ${web_after} MB
  web  reduction     $(pct "$web_before" "$web_after")

EOF

report="${PIPELINE_DIR}/docs/image-size-report.md"
{
  echo "## ${SERVICE_KEY} — measured $(date -u +%Y-%m-%d)"
  echo
  echo "| image | baseline | optimised | reduction |"
  echo "|---|---|---|---|"
  echo "| api | ${api_before} MB | ${api_after} MB | $(pct "$api_before" "$api_after") |"
  echo "| web | ${web_before} MB | ${web_after} MB | $(pct "$web_before" "$web_after") |"
  echo
  echo "Layer count (api): $(layers "measure/${SERVICE_KEY}-api:baseline") -> $(layers "measure/${SERVICE_KEY}-api:optimised")"
  echo
} >> "$report"
echo "Appended to ${report}"
echo
echo "Put the REAL numbers on the resume. Not these ones unless you ran this."
