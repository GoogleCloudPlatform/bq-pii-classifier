#!/bin/bash

#
# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#

#
# One-time preparation of a project for tests/integration/run.sh.
#
#     PROJECT_ID=<project> tests/integration/bootstrap.sh
#
# Use it for a personal dev project and for the shared project CI deploys to;
# the only difference is CI_SERVICE_ACCOUNT, which when set also grants the
# federated GitHub Actions identity what it needs.
#
# Idempotent: safe to re-run after a failure or when the role list changes.
# It does not create the project or link billing, so it stays usable in
# organizations where neither is self-service. Create the project first.
#
# Where it can, it calls the repository's own deployment scripts so the
# documented path itself gets exercised; anything the published guide misses is
# applied in the clearly marked sections below.
#

# shellcheck source=tests/integration/lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
require_project

OPERATOR="$(operator_principal)"
# Optional. The GitHub Actions service account federated through Workload
# Identity. Unset for a purely local bootstrap.
CI_SERVICE_ACCOUNT="${CI_SERVICE_ACCOUNT:-}"

hdr "Preparing ${PROJECT_ID} for integration tests"
echo "  Region    ${COMPUTE_REGION} (data: ${DATA_REGION})"
echo "  Operator  ${OPERATOR}"
echo "  CI SA     ${CI_SERVICE_ACCOUNT:-<none, local bootstrap>}"

# ---------------------------------------------------------------------------
# 1. Project and billing
# ---------------------------------------------------------------------------
gcloud projects describe "${PROJECT_ID}" >/dev/null 2>&1 \
  || die "Project ${PROJECT_ID} does not exist or is not visible to $(operator_account)"

[[ "$(gcloud billing projects describe "${PROJECT_ID}" \
       --format='value(billingEnabled)' 2>/dev/null)" == "True" ]] \
  || die "Billing is not enabled on ${PROJECT_ID}; link a billing account first"

PROJECT_NUMBER="$(gcloud projects describe "${PROJECT_ID}" --format='value(projectNumber)')"
ok "Project ${PROJECT_ID} (${PROJECT_NUMBER}) with billing enabled"

# ---------------------------------------------------------------------------
# 2. APIs
#
# The published guide lists four APIs (resource manager, IAM, data catalog,
# artifact registry). Terraform enables a few more itself, but the rest have to
# be on before the first apply or it fails part way through.
#
# sts and iamcredentials are not needed by the solution at all; they are what
# Workload Identity Federation uses to exchange a GitHub Actions OIDC token for
# a Google credential, so CI cannot authenticate without them.
# ---------------------------------------------------------------------------
APIS=(
  cloudresourcemanager.googleapis.com
  iam.googleapis.com
  iamcredentials.googleapis.com
  sts.googleapis.com
  serviceusage.googleapis.com
  datacatalog.googleapis.com
  artifactregistry.googleapis.com
  dlp.googleapis.com
  bigquery.googleapis.com
  bigqueryconnection.googleapis.com
  storage.googleapis.com
  run.googleapis.com
  pubsub.googleapis.com
  cloudscheduler.googleapis.com
  cloudfunctions.googleapis.com
  cloudbuild.googleapis.com
  eventarc.googleapis.com
  logging.googleapis.com
  datastore.googleapis.com
  firestore.googleapis.com
  appengine.googleapis.com
)

# `gcloud services enable` rejects more than 20 services in one call with
# SU_MAX_BATCH_SIZE_EXCEEDED ("Number of services must not exceed the maximum
# batch size (20)"), and this list is longer than that, so enable it in
# batches. Keep the batch size at or below 20 when adding APIs.
API_BATCH_SIZE=20
log "Enabling ${#APIS[@]} APIs in batches of ${API_BATCH_SIZE} (this takes a minute)"
for (( offset = 0; offset < ${#APIS[@]}; offset += API_BATCH_SIZE )); do
  batch=( "${APIS[@]:offset:API_BATCH_SIZE}" )
  log "  batch of ${#batch[@]}"
  gcloud services enable "${batch[@]}" --project="${PROJECT_ID}"
done
ok "APIs enabled"

# ---------------------------------------------------------------------------
# 3. DLP service agent
#
# The deployment guide warns that the first apply fails in a project where DLP
# has never run, because the service agent does not exist yet, and suggests
# running a sample DLP job. Creating the service identity directly is
# deterministic and instant.
# ---------------------------------------------------------------------------
log "Creating the DLP service agent"
gcloud beta services identity create --service=dlp.googleapis.com \
  --project="${PROJECT_ID}" >/dev/null
ok "DLP service agent ready"

# ---------------------------------------------------------------------------
# 4. Terraform service account
# ---------------------------------------------------------------------------
# The repository script is not idempotent on service account creation but
# tolerates the resulting error, and re-granting a role is a no-op, so it is
# safe to run on every bootstrap.
log "Applying the Terraform SA roles through the repository's own script"
( cd "${REPO_DIR}" && ./scripts/prepare_terraform_service_account_on_host_project.sh ) \
  >/tmp/bqpii_tf_sa.log 2>&1 \
  || warn "prepare_terraform_service_account_on_host_project.sh reported errors (log: /tmp/bqpii_tf_sa.log)"
ok "Terraform SA ${TF_SA_EMAIL}"

# The guide never grants the caller the right to impersonate the Terraform SA,
# but terraform/main.tf sets impersonate_service_account on both providers, so
# every apply fails without this.
log "Granting ${OPERATOR} impersonation rights on the Terraform SA"
gcloud iam service-accounts add-iam-policy-binding "${TF_SA_EMAIL}" \
  --member="${OPERATOR}" \
  --role="roles/iam.serviceAccountTokenCreator" --quiet >/dev/null
ok "Impersonation granted"

# Roles the published list omits but the modules need:
#   cloudbuild.builds.editor - Cloud Functions gen2 deploys run a Cloud Build
#   artifactregistry.admin   - gen2 function images land in Artifact Registry
#   eventarc.admin           - gen2 function plumbing
#   bigquery.admin           - routines, jobs and dataset IAM beyond dataEditor
log "Granting the Terraform SA the roles the guide omits"
for role in \
  roles/cloudbuild.builds.editor \
  roles/artifactregistry.admin \
  roles/eventarc.admin \
  roles/bigquery.admin
do
  gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
    --member="serviceAccount:${TF_SA_EMAIL}" --role="${role}" --quiet >/dev/null
done
ok "Extra Terraform SA roles granted"

# ---------------------------------------------------------------------------
# 5. State bucket
#
# Holds the Terraform state and the integration lock object.
# ---------------------------------------------------------------------------
if gcloud storage buckets describe "${BUCKET}" >/dev/null 2>&1; then
  ok "State bucket ${BUCKET} already exists"
else
  log "Creating state bucket ${BUCKET}"
  gcloud storage buckets create "${BUCKET}" \
    --project="${PROJECT_ID}" --location="${COMPUTE_REGION}" \
    --uniform-bucket-level-access
  ok "State bucket created"
fi

# ---------------------------------------------------------------------------
# 6. Artifact Registry repository
# ---------------------------------------------------------------------------
if gcloud artifacts repositories describe "${DOCKER_REPO_NAME}" \
     --location="${COMPUTE_REGION}" >/dev/null 2>&1; then
  ok "Artifact Registry repository already exists"
else
  log "Creating Artifact Registry repository ${DOCKER_REPO_NAME}"
  gcloud artifacts repositories create "${DOCKER_REPO_NAME}" \
    --repository-format=docker --project="${PROJECT_ID}" \
    --location="${COMPUTE_REGION}" --description="bq-pii-classifier service images"
  ok "Artifact Registry repository created"
fi

# ---------------------------------------------------------------------------
# 7. Cloud Build service account
#
# Builds run as a dedicated service account rather than the Compute Engine
# default one. Organizations that enforce
# constraints/iam.automaticIamGrantsForDefaultServiceAccounts leave that
# default account with no Editor role, so a plain `gcloud builds submit` cannot
# push images or write logs. A dedicated account is least privilege anywhere
# else, so this is not conditional.
# ---------------------------------------------------------------------------
if gcloud iam service-accounts describe "${BUILD_SA_EMAIL}" >/dev/null 2>&1; then
  ok "Cloud Build SA already exists"
else
  log "Creating Cloud Build SA ${BUILD_SA}"
  gcloud iam service-accounts create "${BUILD_SA}" \
    --display-name="Cloud Build runner for bq-pii-classifier" >/dev/null
  ok "Cloud Build SA created"
fi

for role in \
  roles/logging.logWriter \
  roles/artifactregistry.writer \
  roles/storage.objectAdmin
do
  gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
    --member="serviceAccount:${BUILD_SA_EMAIL}" --role="${role}" --quiet >/dev/null
done
ok "Cloud Build SA roles granted"

# With --default-buckets-behavior=regional-user-owned-bucket, Cloud Build wants
# to create its own regional logs bucket on first use, which would need
# storage.buckets.create across the whole project. Pre-creating both buckets at
# the names Cloud Build derives keeps the build SA down to object-level access.
CLOUDBUILD_LOGS_BUCKET="gs://${PROJECT_NUMBER}-${COMPUTE_REGION}-cloudbuild-logs"
CLOUDBUILD_SOURCE_BUCKET="gs://${PROJECT_ID}_${COMPUTE_REGION}_cloudbuild"
for bucket in "${CLOUDBUILD_LOGS_BUCKET}" "${CLOUDBUILD_SOURCE_BUCKET}"; do
  if gcloud storage buckets describe "${bucket}" >/dev/null 2>&1; then
    ok "${bucket} already exists"
  else
    log "Pre-creating ${bucket}"
    gcloud storage buckets create "${bucket}" \
      --project="${PROJECT_ID}" --location="${COMPUTE_REGION}" \
      --uniform-bucket-level-access
  fi
  # Cloud Build reads bucket metadata, which object-level roles do not cover.
  # Scoped to these two buckets rather than storage.admin project wide.
  gcloud storage buckets add-iam-policy-binding "${bucket}" \
    --member="serviceAccount:${BUILD_SA_EMAIL}" \
    --role="roles/storage.admin" --quiet >/dev/null
done
ok "Cloud Build buckets ready"

# Cloud Functions gen2 still builds through the Compute Engine default service
# account, because the bq-remote-function module does not set
# build_config.service_account. Under the default-SA org policy above it needs
# these three roles explicitly.
COMPUTE_DEFAULT_SA="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"
log "Granting build roles to the Compute Engine default SA for gen2 functions"
for role in \
  roles/logging.logWriter \
  roles/artifactregistry.writer \
  roles/storage.objectViewer
do
  gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
    --member="serviceAccount:${COMPUTE_DEFAULT_SA}" --role="${role}" --quiet >/dev/null
done
ok "Compute default SA prepared"

# ---------------------------------------------------------------------------
# 8. Test reader service account
#
# Deliberately granted only enough to run a query and read table data. It must
# NOT get roles/datacatalog.categoryFineGrainedReader: run.sh asserts this
# identity is denied on a tagged column and served an untagged one, which is
# what proves column-level access control is in force rather than merely
# configured.
# ---------------------------------------------------------------------------
if gcloud iam service-accounts describe "${TEST_READER_SA_EMAIL}" >/dev/null 2>&1; then
  ok "Test reader SA already exists"
else
  log "Creating test reader SA ${TEST_READER_SA}"
  gcloud iam service-accounts create "${TEST_READER_SA}" \
    --display-name="Unprivileged reader for PII access-control assertions" >/dev/null
  ok "Test reader SA created"
fi

for role in roles/bigquery.dataViewer roles/bigquery.jobUser; do
  gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
    --member="serviceAccount:${TEST_READER_SA_EMAIL}" --role="${role}" --quiet >/dev/null
done
gcloud iam service-accounts add-iam-policy-binding "${TEST_READER_SA_EMAIL}" \
  --member="${OPERATOR}" \
  --role="roles/iam.serviceAccountTokenCreator" --quiet >/dev/null
ok "Test reader SA prepared (no fine-grained reader role, by design)"

# ---------------------------------------------------------------------------
# 9. CI service account (optional)
#
# The identity GitHub Actions federates into through Workload Identity. It runs
# the same harness a developer runs, so it needs to submit builds, apply
# Terraform through impersonation, trigger the scheduler, read the run's logs
# and take the lock. Skipped entirely when CI_SERVICE_ACCOUNT is unset, which
# is the normal case for a local dev project.
# ---------------------------------------------------------------------------
if [[ -z "${CI_SERVICE_ACCOUNT}" ]]; then
  log "CI_SERVICE_ACCOUNT is unset; skipping the CI grants"
else
  hdr "Granting the CI service account ${CI_SERVICE_ACCOUNT}"

  #   cloudbuild.builds.editor         submit the image build
  #   artifactregistry.writer          the build pushes images
  #   cloudscheduler.admin             resume, run and pause the scheduler job
  #   logging.viewer                   poll the run's progress in Cloud Logging
  #   bigquery.admin                   seed and inspect the fixture dataset
  #   iam.serviceAccountUser           act as the build SA on `builds submit`
  #   serviceusage.serviceUsageConsumer  bill the API calls to this project
  #   storage.bucketViewer             see below; must be project level
  #
  # storage.bucketViewer is the one that is easy to get wrong, so it is worth
  # being explicit about why it is here and why it is not bucket scoped.
  #
  # Before uploading the source, `gcloud builds submit` looks the staging
  # bucket up with a LIST call:
  #
  #   GET /storage/v1/b?prefix=<project>_<region>_cloudbuild&project=<project>
  #
  # storage.buckets.list is evaluated against the *project*, not against any
  # bucket, so a bucket-level binding can never satisfy it no matter how many
  # buckets are granted or how broad the role on them is. When it is missing
  # the call returns 403 and gcloud reports:
  #
  #   The user is forbidden from accessing the bucket
  #   [<project>_<region>_cloudbuild]
  #
  # which names a single bucket and sends the reader off to check that
  # bucket's IAM, where everything looks correct. The bucket-scoped grants
  # further down are still required, for reading and writing the objects; they
  # are simply a different permission. roles/storage.bucketViewer is the
  # narrowest predefined role carrying storage.buckets.list: checked against
  # storage.legacyBucketReader, storage.objectViewer, storage.objectAdmin and
  # browser, none of which include it, and cloudbuild.builds.editor carries no
  # storage permission at all.
  for role in \
    roles/cloudbuild.builds.editor \
    roles/artifactregistry.writer \
    roles/cloudscheduler.admin \
    roles/logging.viewer \
    roles/bigquery.admin \
    roles/iam.serviceAccountUser \
    roles/serviceusage.serviceUsageConsumer \
    roles/storage.bucketViewer
  do
    gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
      --member="serviceAccount:${CI_SERVICE_ACCOUNT}" --role="${role}" --quiet >/dev/null
  done
  ok "Project roles granted"

  # Terraform runs as TF_SA, builds run as BUILD_SA, and the access-control
  # assertion mints a token for TEST_READER_SA. All three are impersonation.
  for sa in "${TF_SA_EMAIL}" "${BUILD_SA_EMAIL}" "${TEST_READER_SA_EMAIL}"; do
    gcloud iam service-accounts add-iam-policy-binding "${sa}" \
      --member="serviceAccount:${CI_SERVICE_ACCOUNT}" \
      --role="roles/iam.serviceAccountTokenCreator" --quiet >/dev/null
    echo "    can impersonate ${sa}"
  done
  ok "Impersonation granted"

  # Bucket-scoped rather than project-wide storage access:
  #   state bucket    Terraform state, plus the lock object, which needs
  #                   object create and delete rather than only read
  #   cloudbuild      `gcloud builds submit` tars the source and uploads it as
  #                   the *caller*, before the build service account is
  #                   involved at all. roles/cloudbuild.builds.editor carries
  #                   no storage permission, so without this the first CI run
  #                   fails on storage.objects.create. A developer rarely hits
  #                   it because they are usually project Owner.
  for bucket in "${BUCKET}" "${CLOUDBUILD_SOURCE_BUCKET}" "${CLOUDBUILD_LOGS_BUCKET}"; do
    gcloud storage buckets add-iam-policy-binding "${bucket}" \
      --member="serviceAccount:${CI_SERVICE_ACCOUNT}" \
      --role="roles/storage.admin" --quiet >/dev/null
    echo "    storage.admin on ${bucket}"
  done
  ok "Bucket access granted"
fi

hdr "Bootstrap complete"
cat <<EOF
  Project        ${PROJECT_ID} (${PROJECT_NUMBER})
  Region         ${COMPUTE_REGION} (data: ${DATA_REGION})
  State bucket   ${BUCKET}
  Terraform SA   ${TF_SA_EMAIL}
  Build SA       ${BUILD_SA_EMAIL}
  Test reader    ${TEST_READER_SA_EMAIL}

  Next: PROJECT_ID=${PROJECT_ID} tests/integration/run.sh
EOF
