#!/usr/bin/env bash
# Create or update the Cloud Scheduler jobs that turn mynet prod on and off (pilot hours).
#
#   PROJECT=<id> ./deploy/gcp/schedule.sh            on Mon-Fri 08:00, off Mon-Fri 20:00 (America/Costa_Rica)
#   PROJECT=<id> ./deploy/gcp/schedule.sh --remove   delete the jobs (prod stays as it is: run power.sh on)
#
# gcloud offers no PATCH for HTTP jobs, so each job POSTs with X-HTTP-Method-Override: PATCH, which Google APIs honour.
# Each job retries up to 5 times (Cloud SQL answers 409 while another operation, such as maintenance, is running).
# Four jobs call Google's APIs directly with a dedicated service account, so nothing in the app changes.
# They do what deploy/gcp/power.sh does: the database starts at 07:30 (a start has taken ~10 min) so it is ready when traffic opens at 08:00.
set -euo pipefail

: "${PROJECT:?set PROJECT}"
REGION="${REGION:-us-central1}"
TZ_NAME="America/Costa_Rica"
SA="mynet-scheduler@${PROJECT}.iam.gserviceaccount.com"
SQL_URI="https://sqladmin.googleapis.com/v1/projects/${PROJECT}/instances/mynet"
RUN_URI="https://run.googleapis.com/v2/projects/${PROJECT}/locations/${REGION}/services/mynet?updateMask=ingress"
g() { gcloud --project "$PROJECT" --quiet "$@"; }
exists() { "$@" >/dev/null 2>&1; }

if [ "${1:-}" = "--remove" ]; then
  for j in mynet-db-on mynet-app-on mynet-app-off mynet-db-off; do
    exists g scheduler jobs describe "$j" --location "$REGION" && g scheduler jobs delete "$j" --location "$REGION"
  done
  echo "schedule removed"; exit 0
fi

g services enable cloudscheduler.googleapis.com
exists g iam service-accounts describe "$SA" || g iam service-accounts create mynet-scheduler --display-name "mynet on/off schedule"
for role in roles/cloudsql.editor roles/run.developer; do
  g projects add-iam-policy-binding "$PROJECT" --member "serviceAccount:${SA}" --role "$role" --condition=None >/dev/null
done
g iam service-accounts add-iam-policy-binding "mynet-runtime@${PROJECT}.iam.gserviceaccount.com" \
  --member "serviceAccount:${SA}" --role roles/iam.serviceAccountUser >/dev/null

job() { # name cron uri body
  local verb=create headers=--headers
  exists g scheduler jobs describe "$1" --location "$REGION" && { verb=update; headers=--update-headers; }
  g scheduler jobs "$verb" http "$1" --location "$REGION" --schedule "$2" --time-zone "$TZ_NAME" \
    --uri "$3" --http-method POST --message-body "$4" \
    "$headers" Content-Type=application/json,X-HTTP-Method-Override=PATCH \
    --max-retry-attempts 5 --min-backoff 60s --max-backoff 300s \
    --oauth-service-account-email "$SA" --oauth-token-scope https://www.googleapis.com/auth/cloud-platform >/dev/null
  echo "   $verb $1 ($2 ${TZ_NAME})"
}
job mynet-db-on   "30 7 * * 1-5" "$SQL_URI" '{"settings":{"activationPolicy":"ALWAYS"}}'
job mynet-app-on  "0 8 * * 1-5"  "$RUN_URI" '{"ingress":"INGRESS_TRAFFIC_ALL"}'
job mynet-app-off "0 20 * * 1-5" "$RUN_URI" '{"ingress":"INGRESS_TRAFFIC_INTERNAL_ONLY"}'
job mynet-db-off  "5 20 * * 1-5" "$SQL_URI" '{"settings":{"activationPolicy":"NEVER"}}'
echo "schedule set"
