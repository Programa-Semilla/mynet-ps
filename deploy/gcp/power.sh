#!/usr/bin/env bash
# Turn the whole mynet prod off or on, or show its state (pilot-stage cost saving).
#
#   PROJECT=<id> ./deploy/gcp/power.sh status
#   PROJECT=<id> ./deploy/gcp/power.sh off     public traffic blocked, database stopped
#   PROJECT=<id> ./deploy/gcp/power.sh on      database started (waits for it), public traffic allowed
#
# The same two steps run on a schedule (deploy/gcp/schedule.sh): on Mon-Fri 08:00 (database 07:30), off 20:00, Costa Rica time.
# A manual `on` outside those hours lasts until the next scheduled `off`.
#
# "Off" is two changes, nothing deleted:
#   - Cloud Run ingress -> internal: a public request gets Google's 404 and no instance starts, so the app costs $0.
#   - Cloud SQL activation policy -> NEVER: the database stops; only its storage is billed.
# While off, run `on` before deploy.sh: migrations and the new revision need the database.
set -euo pipefail

: "${PROJECT:?set PROJECT}"
REGION="${REGION:-us-central1}"
g() { gcloud --project "$PROJECT" --quiet "$@"; }

ingress() { g run services describe mynet --region "$REGION" --format='value(metadata.annotations."run.googleapis.com/ingress")'; }
# Cloud SQL refuses a change (409) while another operation runs, e.g. the maintenance pass right after a start.
wait_db_idle() {
  for _ in $(seq 1 120); do
    [ -z "$(g sql operations list --instance mynet --filter='status!=DONE' --format='value(name)' --limit 5)" ] && return 0
    sleep 10
  done
  echo "a database operation is still running after 20 minutes" >&2; return 1
}
db() { g sql instances describe mynet --format='value(settings.activationPolicy,state)'; }

case "${1:-}" in
  status)
    echo "app ingress: $(ingress)   (all = on, internal = off)"
    echo "database:    $(db)   (ALWAYS RUNNABLE = on, NEVER STOPPED = off)"
    ;;
  off)
    echo "-> blocking public traffic"
    g run services update mynet --region "$REGION" --ingress internal >/dev/null
    echo "-> stopping the database"
    wait_db_idle
    g sql instances patch mynet --activation-policy NEVER --async >/dev/null
    echo "off."
    ;;
  on)
    echo "-> starting the database (takes a few minutes)"
    wait_db_idle
    # --async: a start can outlast gcloud's own wait (seen: ~10 min), so poll for up to 20 minutes instead.
    g sql instances patch mynet --activation-policy ALWAYS --async >/dev/null
    for _ in $(seq 1 120); do [ "$(g sql instances describe mynet --format='value(state)')" = RUNNABLE ] && break; sleep 10; done
    wait_db_idle
    echo "-> allowing public traffic"
    g run services update mynet --region "$REGION" --ingress all >/dev/null
    URL="$(g run services describe mynet --region "$REGION" --format='value(status.url)')"
    curl -fsS -o /dev/null -w "on. ${URL}/api/ready -> %{http_code}\n" "${URL}/api/ready"
    ;;
  *) echo "usage: PROJECT=<id> $0 status|on|off" >&2; exit 2 ;;
esac
