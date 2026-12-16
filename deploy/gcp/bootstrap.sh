#!/usr/bin/env bash
# One-time setup of the mynet prod project on Google Cloud. Idempotent: safe to re-run.
#
#   ./deploy/gcp/bootstrap.sh <project-id>
#
# Creates: APIs, Artifact Registry repo, runtime and deploy service accounts, Cloud SQL
# (PostgreSQL 17, db-f1-micro, zonal, daily backups), the database and its user, the secrets the
# service reads, and Workload Identity Federation for GitHub Actions deploys.
# Needs: gcloud signed in as a project owner, openssl, node (for VAPID keys).
set -euo pipefail

PROJECT="${1:?usage: bootstrap.sh <project-id>}"
REGION="${REGION:-us-central1}"
REPO_SLUG="${REPO_SLUG:-Programa-Semilla/mynet-ps}"
INSTANCE="mynet"
DB_NAME="mynet_prod"
DB_USER="mynet"
RUNTIME="mynet-runtime@${PROJECT}.iam.gserviceaccount.com"
DEPLOY="mynet-deploy@${PROJECT}.iam.gserviceaccount.com"
g() { gcloud --project "$PROJECT" --quiet "$@"; }
exists() { "$@" >/dev/null 2>&1; }
step() { printf '\n== %s\n' "$*"; }
secret() { # name value — adds a version only when the secret is new
  exists g secrets describe "$1" || { g secrets create "$1" --replication-policy=automatic >/dev/null; printf '%s' "$2" | g secrets versions add "$1" --data-file=- >/dev/null; echo "   created secret $1"; }
}

step "APIs"
g services enable run.googleapis.com sqladmin.googleapis.com artifactregistry.googleapis.com \
  secretmanager.googleapis.com iamcredentials.googleapis.com sts.googleapis.com iam.googleapis.com

step "Artifact Registry"
exists g artifacts repositories describe mynet --location "$REGION" \
  || g artifacts repositories create mynet --repository-format=docker --location "$REGION"

step "Service accounts"
exists g iam service-accounts describe "$RUNTIME" || g iam service-accounts create mynet-runtime --display-name "mynet runtime"
exists g iam service-accounts describe "$DEPLOY" || g iam service-accounts create mynet-deploy --display-name "mynet deploy (GitHub Actions)"
g projects add-iam-policy-binding "$PROJECT" --member "serviceAccount:${RUNTIME}" --role roles/cloudsql.client --condition=None >/dev/null
for role in roles/run.admin roles/artifactregistry.writer roles/cloudsql.client roles/secretmanager.secretAccessor; do
  g projects add-iam-policy-binding "$PROJECT" --member "serviceAccount:${DEPLOY}" --role "$role" --condition=None >/dev/null
done
g iam service-accounts add-iam-policy-binding "$RUNTIME" --member "serviceAccount:${DEPLOY}" --role roles/iam.serviceAccountUser >/dev/null

step "Cloud SQL (PostgreSQL 17, db-f1-micro, zonal, daily backups)"
exists g sql instances describe "$INSTANCE" || g sql instances create "$INSTANCE" --region "$REGION" \
  --database-version POSTGRES_17 --edition ENTERPRISE --tier db-f1-micro --availability-type zonal \
  --storage-type HDD --storage-size 10 --backup-start-time 07:00
exists g sql databases describe "$DB_NAME" --instance "$INSTANCE" || g sql databases create "$DB_NAME" --instance "$INSTANCE"

step "Secrets"
if ! exists g secrets describe mynet-database-url; then
  DB_PASSWORD="$(openssl rand -hex 24)"
  if exists g sql users describe "$DB_USER" --instance "$INSTANCE"; then
    g sql users set-password "$DB_USER" --instance "$INSTANCE" --password "$DB_PASSWORD"
  else
    g sql users create "$DB_USER" --instance "$INSTANCE" --password "$DB_PASSWORD"
  fi
  secret mynet-database-url "postgresql://${DB_USER}:${DB_PASSWORD}@127.0.0.1:5432/${DB_NAME}"
fi
secret mynet-auth-password-pepper "$(openssl rand -hex 32)"
secret mynet-auth-attempt-hash-key "$(openssl rand -hex 32)"
if ! exists g secrets describe mynet-push-vapid-private-key; then
  KEYS="$(node -e "const w=require('web-push');console.log(JSON.stringify(w.generateVAPIDKeys()))" 2>/dev/null \
    || (cd apps/api && node -e "const w=require('web-push');console.log(JSON.stringify(w.generateVAPIDKeys()))"))"
  secret mynet-push-vapid-private-key "$(node -pe "JSON.parse(process.argv[1]).privateKey" "$KEYS")"
  secret mynet-push-vapid-public-key "$(node -pe "JSON.parse(process.argv[1]).publicKey" "$KEYS")"
fi
# MAIL_SMTP_URL is the operator's: bootstrap refuses to invent one. Add it before the first deploy:
#   printf '%s' 'smtps://user:pass@smtp.example:465' | gcloud secrets create mynet-mail-smtp-url --data-file=-
exists g secrets describe mynet-mail-smtp-url || echo "   NOTE: secret mynet-mail-smtp-url is missing; the API will not start without it"
for s in mynet-database-url mynet-auth-password-pepper mynet-auth-attempt-hash-key mynet-push-vapid-private-key mynet-mail-smtp-url; do
  exists g secrets describe "$s" || continue
  g secrets add-iam-policy-binding "$s" --member "serviceAccount:${RUNTIME}" --role roles/secretmanager.secretAccessor >/dev/null
done

step "Workload Identity Federation for ${REPO_SLUG}"
PROJECT_NUMBER="$(gcloud projects describe "$PROJECT" --format='value(projectNumber)')"
exists g iam workload-identity-pools describe github --location global \
  || g iam workload-identity-pools create github --location global --display-name "GitHub Actions"
exists g iam workload-identity-pools providers describe github --location global --workload-identity-pool github \
  || g iam workload-identity-pools providers create-oidc github --location global --workload-identity-pool github \
       --issuer-uri https://token.actions.githubusercontent.com \
       --attribute-mapping "google.subject=assertion.sub,attribute.repository=assertion.repository,attribute.ref=assertion.ref" \
       --attribute-condition "assertion.repository == '${REPO_SLUG}'"
g iam service-accounts add-iam-policy-binding "$DEPLOY" --role roles/iam.workloadIdentityUser \
  --member "principalSet://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/github/attribute.repository/${REPO_SLUG}" >/dev/null

echo
echo "bootstrap done. GitHub secrets for .github/workflows/deploy.yml:"
echo "  GCP_PROJECT_ID=${PROJECT}"
echo "  WIF_PROVIDER=projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/github/providers/github"
echo "  DEPLOY_SERVICE_ACCOUNT=${DEPLOY}"
