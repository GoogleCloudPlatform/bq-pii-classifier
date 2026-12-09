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
# Shared configuration and helpers for the live integration test.
#
# Sourced by every script under tests/integration; not meant to be executed
# directly. Configuration is entirely environment driven, so the same scripts
# run unchanged against a developer's own project and against the shared
# project CI uses. PROJECT_ID is the only required variable.
#

set -euo pipefail

INTEGRATION_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_DIR="$(cd "${INTEGRATION_DIR}/../.." && pwd)"
export INTEGRATION_DIR REPO_DIR

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

# Required. The project the solution is deployed into and asserted against.
export PROJECT_ID="${PROJECT_ID:-}"

# Where the solution's compute and data resources live. DATA_REGION follows
# COMPUTE_REGION so a caller that only knows one region needs to set one value.
export COMPUTE_REGION="${COMPUTE_REGION:-us-central1}"
export DATA_REGION="${DATA_REGION:-${COMPUTE_REGION}}"

# Dataset holding the synthetic PII fixtures the assertions run against.
export TEST_DATASET="${TEST_DATASET:-bqpii_integration_fixtures}"
# Dataset the solution creates for its own config, results and views.
export SOLUTION_DATASET="${SOLUTION_DATASET:-bq_pii_classifier}"

export DOCKER_REPO_NAME="${DOCKER_REPO_NAME:-bq-pii-classifier}"

# Service accounts. TF_SA is the identity Terraform impersonates (see
# terraform/main.tf); the other two are created by bootstrap.sh.
export TF_SA="${TF_SA:-bq-pii-classifier-terraform}"
export BUILD_SA="${BUILD_SA:-bqpii-cloudbuild}"
export TEST_READER_SA="${TEST_READER_SA:-bqpii-test-reader}"

# Image tag. Defaults to the short git SHA of the checked out commit so two
# branches testing at the same time never overwrite each other's images, and so
# the deployed revision is traceable back to a commit. A detached or shallow
# checkout still resolves a SHA; the fallback only matters outside a git tree.
export IMAGE_TAG="${IMAGE_TAG:-$(git -C "${REPO_DIR}" rev-parse --short HEAD 2>/dev/null || echo "latest")}"

# Set by run.sh --dry-run. Every GCP-touching call goes through run_cmd, which
# prints instead of executing while this is true.
export DRY_RUN="${DRY_RUN:-false}"

# ---------------------------------------------------------------------------
# Derived values (only meaningful once PROJECT_ID is known)
# ---------------------------------------------------------------------------
if [[ -n "${PROJECT_ID}" ]]; then
  export CLOUDSDK_CORE_PROJECT="${PROJECT_ID}"
  # Also holds the Terraform state and the integration lock object.
  export BUCKET_NAME="${PROJECT_ID}-bq-pii-classifier"
  export BUCKET="gs://${BUCKET_NAME}"
  export TF_SA_EMAIL="${TF_SA}@${PROJECT_ID}.iam.gserviceaccount.com"
  export BUILD_SA_EMAIL="${BUILD_SA}@${PROJECT_ID}.iam.gserviceaccount.com"
  export TEST_READER_SA_EMAIL="${TEST_READER_SA}@${PROJECT_ID}.iam.gserviceaccount.com"

  _registry="${COMPUTE_REGION}-docker.pkg.dev/${PROJECT_ID}/${DOCKER_REPO_NAME}"
  export TAGGING_DISPATCHER_IMAGE="${_registry}/bqsc-tagging-dispatcher-service:${IMAGE_TAG}"
  export INSPECTION_DISPATCHER_IMAGE="${_registry}/bqsc-inspection-dispatcher-service:${IMAGE_TAG}"
  export INSPECTOR_IMAGE="${_registry}/bqsc-inspector-service:${IMAGE_TAG}"
  export TAGGER_IMAGE="${_registry}/bqsc-tagger-service:${IMAGE_TAG}"
fi

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------
_c_reset=$'\033[0m'; _c_blue=$'\033[34m'; _c_green=$'\033[32m'
_c_yellow=$'\033[33m'; _c_red=$'\033[31m'; _c_bold=$'\033[1m'; _c_dim=$'\033[2m'

log()  { printf '%s==>%s %s\n' "${_c_blue}" "${_c_reset}" "$*"; }
ok()   { printf '%s  ok%s %s\n' "${_c_green}" "${_c_reset}" "$*"; }
warn() { printf '%swarn%s %s\n' "${_c_yellow}" "${_c_reset}" "$*" >&2; }
die()  { printf '%sfail%s %s\n' "${_c_red}" "${_c_reset}" "$*" >&2; exit 1; }
hdr()  { printf '\n%s%s%s\n' "${_c_bold}" "$*" "${_c_reset}"; }

# ---------------------------------------------------------------------------
# Dry-run plumbing
# ---------------------------------------------------------------------------

# True when the caller asked for a dry run.
dry_run() { [[ "${DRY_RUN}" == "true" ]]; }

# Print a command, and execute it only outside dry-run mode. What gets printed
# is the exact argv that would have run, so --dry-run output doubles as a
# description of what the harness does to a project.
run_cmd() {
  if dry_run; then
    printf '%s  would run:%s %s\n' "${_c_dim}" "${_c_reset}" "$(printf '%q ' "$@")"
    return 0
  fi
  "$@"
}

# Describe work that is a poll loop or a branch rather than one command, so a
# dry run still shows the stage doing something.
dry_note() {
  printf '%s  would do:%s %s\n' "${_c_dim}" "${_c_reset}" "$*"
}

# ---------------------------------------------------------------------------
# Preconditions
# ---------------------------------------------------------------------------
require_project() {
  [[ -n "${PROJECT_ID}" ]] \
    || die "PROJECT_ID is not set. See tests/integration/README.md."
}

# terraform/terraform.tf declares required_version >= 1.12.1.
require_terraform() {
  if ! command -v terraform >/dev/null 2>&1; then
    dry_run && { warn "terraform is not on PATH (tolerated in a dry run)"; return 0; }
    die "terraform not found on PATH"
  fi
  local version
  version="$(terraform version -json \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["terraform_version"])')"
  printf '%s\n%s\n' "1.12.1" "${version}" | sort -V -C \
    || die "terraform ${version} is older than the required 1.12.1"
}

# ---------------------------------------------------------------------------
# Identity
# ---------------------------------------------------------------------------

# The account the run is attributed to: a developer locally, the federated
# service account in CI. It must be able to impersonate the Terraform service
# account, and it is the principal granted fine-grained reader access in the
# rendered tfvars. CI sets OPERATOR_ACCOUNT explicitly rather than relying on
# whichever credential gcloud happens to consider active.
operator_account() {
  if [[ -n "${OPERATOR_ACCOUNT:-}" ]]; then
    printf '%s\n' "${OPERATOR_ACCOUNT}"
    return 0
  fi
  # awk rather than head: head closes the pipe early, which trips pipefail.
  gcloud auth list --filter=status:ACTIVE --format='value(account)' 2>/dev/null \
    | awk 'NR==1'
}

# The operator account as an IAM member, with the right principal type prefix.
operator_principal() {
  local account
  account="$(operator_account)"
  [[ -n "${account}" ]] \
    || die "No active gcloud account. Run 'gcloud auth login' or set OPERATOR_ACCOUNT."
  case "${account}" in
    *.gserviceaccount.com) printf 'serviceAccount:%s\n' "${account}" ;;
    *) printf 'user:%s\n' "${account}" ;;
  esac
}

# ---------------------------------------------------------------------------
# Calling Google APIs
# ---------------------------------------------------------------------------

# How hard retry() tries before giving up, and the base delay it backs off by.
# The delay grows linearly, so the defaults spend about 30 seconds in total.
export RETRY_ATTEMPTS="${RETRY_ATTEMPTS:-4}"
export RETRY_BACKOFF_SECONDS="${RETRY_BACKOFF_SECONDS:-5}"

# Run a command, retrying on failure with a short backoff, and pass its stdout
# through on success.
#
# A single 5xx or timeout from a Google API is ordinary, and without this one
# of them ends a twenty minute run. It is worse than it sounds, because the
# call sites assign into a variable: under `set -e` a non-zero exit inside a
# command substitution ends the script, and because the API's own message went
# to a discarded stderr, it ended it with nothing printed at all. That is how a
# transient Cloud Logging blip once killed a full integration run silently.
#
# Failure and emptiness stay different things. An empty result is a legitimate
# answer that some callers treat as a pass; a failed call is not an answer at
# all, so this returns non-zero and prints the last attempt's stderr, leaving
# the caller to say what it could not determine. Nothing here may let a failed
# call be mistaken for an empty one.
retry() {
  local attempt=1 status out err
  err="$(mktemp)"

  while true; do
    status=0
    out="$("$@" 2>"${err}")" || status=$?

    if (( status == 0 )); then
      printf '%s\n' "${out}"
      rm -f "${err}"
      return 0
    fi

    if (( attempt >= RETRY_ATTEMPTS )); then
      warn "$1 failed ${attempt} time(s), giving up. Last error:"
      sed 's/^/       /' "${err}" >&2
      rm -f "${err}"
      return "${status}"
    fi

    warn "$1 failed (attempt ${attempt}/${RETRY_ATTEMPTS}), retrying in $(( RETRY_BACKOFF_SECONDS * attempt ))s"
    sleep $(( RETRY_BACKOFF_SECONDS * attempt ))
    attempt=$(( attempt + 1 ))
  done
}

# ---------------------------------------------------------------------------
# BigQuery
# ---------------------------------------------------------------------------

# Run a query and emit raw CSV rows without the header, so callers can parse
# the output without stripping it themselves.
#
# Retried, and non-zero on failure: `set -o pipefail` is what carries a failed
# query out through the pipe, so a caller that ignores the status gets an empty
# result rather than an error. Every caller checks it.
bq_query() {
  retry bq --project_id="${PROJECT_ID}" --location="${DATA_REGION}" query \
    --nouse_legacy_sql --format=csv --quiet "$1" | tail -n +2
}
