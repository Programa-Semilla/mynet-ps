#!/usr/bin/env bash
# Build, migrate and deploy mynet to Cloud Run. Used by .github/workflows/deploy.yml and runnable
# from a dev machine signed in with gcloud.
#
#   PROJECT=<id> APP_DOMAIN=<domain> ./deploy/gcp/deploy.sh [--maintenance on|off] [--no-migrate]
#
# Order matters: migrations run BEFORE the new revision, through a local Cloud SQL Auth Proxy, so
# a bad migration aborts the deploy instead of crash-looping a revision.
set -euo pipefail
cd "$(dirname "$0")/../.."

: "${PROJECT:?set PROJECT}"
: "${APP_DOMAIN:?set APP_DOMAIN}"
REGION="${REGION:-us-central1}"
MAINTENANCE="off"; MIGRATE="true"
while [ $# -gt 0 ]; do
  case "$1" in
    --maintenance) MAINTENANCE="${2:?on|off}"; shift 2 ;;
    --no-migrate) MIGRATE="false"; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

TAG="$(git rev-parse --short=12 HEAD)$(git diff --quiet HEAD || echo -dirty)"
REG="${REGION}-docker.pkg.dev/${PROJECT}/mynet"
export API_IMAGE="${REG}/api:${TAG}" WEB_IMAGE="${REG}/web:${TAG}"
export REGION APP_DOMAIN MAINTENANCE
export RUNTIME_SA="mynet-runtime@${PROJECT}.iam.gserviceaccount.com"
CLOUDSQL_INSTANCE="$(gcloud sql instances describe mynet --project "$PROJECT" --format='value(connectionName)')"
PUSH_VAPID_PUBLIC_KEY="$(gcloud secrets versions access latest --secret mynet-push-vapid-public-key --project "$PROJECT")"
export CLOUDSQL_INSTANCE PUSH_VAPID_PUBLIC_KEY
export PUSH_VAPID_SUBJECT="${PUSH_VAPID_SUBJECT:-mailto:apps@programasemilla.com}"
export MAIL_OPERATOR_ADDRESS="${MAIL_OPERATOR_ADDRESS:-}"
export MAIL_FROM="${MAIL_FROM:-MyNet <no-reply@${APP_DOMAIN}>}"
# Google's front end appends the client to X-Forwarded-For, then Caddy appends its peer.
export TRUSTED_PROXY_HOPS="${TRUSTED_PROXY_HOPS:-2}"

echo "== [1/4] Build and push images (${TAG})"
gcloud auth configure-docker "${REGION}-docker.pkg.dev" --quiet >/dev/null
docker build -f apps/api/Dockerfile -t "$API_IMAGE" .
docker build -f deploy/gcp/web.Dockerfile --build-arg PUSH_VAPID_PUBLIC_KEY="$PUSH_VAPID_PUBLIC_KEY" -t "$WEB_IMAGE" .
docker push -q "$API_IMAGE"; docker push -q "$WEB_IMAGE"

if [ "$MIGRATE" = "true" ]; then
  echo "== [2/4] Migrations through the Cloud SQL Auth Proxy"
  docker rm -f mynet-migrate-proxy >/dev/null 2>&1 || true
  docker run -d --name mynet-migrate-proxy --network host \
    gcr.io/cloud-sql-connectors/cloud-sql-proxy:2.18.2 --port 15432 --token "$(gcloud auth print-access-token)" "$CLOUDSQL_INSTANCE" >/dev/null
  trap 'docker rm -f mynet-migrate-proxy >/dev/null 2>&1 || true' EXIT
  for _ in $(seq 1 30); do (echo > /dev/tcp/127.0.0.1/15432) >/dev/null 2>&1 && break; sleep 1; done
  DB_URL="$(gcloud secrets versions access latest --secret mynet-database-url --project "$PROJECT" | sed 's/127.0.0.1:5432/127.0.0.1:15432/')"
  # migrate.js loads the full API config, so it needs the two required auth secrets as well.
  docker run --rm --network host -e DATABASE_URL="$DB_URL" \
    -e AUTH_PASSWORD_PEPPER="$(gcloud secrets versions access latest --secret mynet-auth-password-pepper --project "$PROJECT")" \
    -e AUTH_ATTEMPT_HASH_KEY="$(gcloud secrets versions access latest --secret mynet-auth-attempt-hash-key --project "$PROJECT")" \
    "$API_IMAGE" node dist/db/migrate.js
fi

echo "== [3/4] Deploy the Cloud Run service"
RENDERED="$(mktemp)"
# shellcheck disable=SC2016  # the literal list is what envsubst wants
envsubst '${REGION} ${RUNTIME_SA} ${WEB_IMAGE} ${API_IMAGE} ${APP_DOMAIN} ${MAINTENANCE} ${TRUSTED_PROXY_HOPS} ${PUSH_VAPID_PUBLIC_KEY} ${PUSH_VAPID_SUBJECT} ${MAIL_FROM} ${MAIL_OPERATOR_ADDRESS} ${CLOUDSQL_INSTANCE}' \
  < deploy/gcp/service.yaml > "$RENDERED"
# shellcheck disable=SC2016
if grep -q '\${' "$RENDERED"; then echo "unrendered variable in service.yaml" >&2; exit 1; fi
gcloud run services replace "$RENDERED" --project "$PROJECT" --region "$REGION" --quiet
gcloud run services add-iam-policy-binding mynet --project "$PROJECT" --region "$REGION" \
  --member allUsers --role roles/run.invoker --quiet >/dev/null

echo "== [4/4] Smoke check"
URL="$(gcloud run services describe mynet --project "$PROJECT" --region "$REGION" --format='value(status.url)')"
curl -fsS -o /dev/null -w "  ${URL}/api/ready -> %{http_code}\n" "${URL}/api/ready"
