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
# Live integration test: deploy this commit of the solution, run it, and assert
# what it actually did to a set of synthetic PII tables.
#
#     PROJECT_ID=<project> tests/integration/run.sh
#     PROJECT_ID=<project> tests/integration/run.sh --dry-run
#
# The same invocation serves a developer's project and the shared project CI
# deploys to; see tests/integration/README.md. Run bootstrap.sh against a
# project once before the first run.
#
# Stages, in order, failing fast on any of them:
#
#   1. take the lock, released on exit through a trap
#   2. build the four service images with Cloud Build
#   3. reset the fixtures, which is what makes a pass attributable to this run
#   4. terraform apply
#   5. trigger an inspection run through Cloud Scheduler
#   6. wait for it by polling Cloud Logging
#   7. assert policy tags, resource labels and column-level access control
#   8. assert the checked-in BigQuery schemas still match the live tables
#   9. apply a second time and assert the DLP results table was not recreated
#
# It deliberately does not terraform destroy at the end. The environment is
# shared and long lived, and the next run re-converges it with its own apply.
#

# shellcheck source=tests/integration/lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# shellcheck source=tests/integration/lib/lock.sh
source "${INTEGRATION_DIR}/lib/lock.sh"

INSPECTION_SCHEDULER="${INSPECTION_SCHEDULER:-inspection-scheduler}"
TAGGER_SERVICE="${TAGGER_SERVICE:-s3-tagger}"
POLL_TIMEOUT_SECONDS="${POLL_TIMEOUT_SECONDS:-1800}"
POLL_INTERVAL_SECONDS="${POLL_INTERVAL_SECONDS:-20}"
# Generous by default, because a cold Maven build in Cloud Build is slow. CI
# lowers it to keep every stage's own timeout inside the job's budget.
BUILD_TIMEOUT="${BUILD_TIMEOUT:-40m}"
# Table the DLP findings land in. Matches the default of
# standard_dlp_results_table_name in terraform/variables.tf, which
# integration.tfvars.tpl does not override.
export DLP_RESULTS_TABLE="${DLP_RESULTS_TABLE:-standard_dlp_results}"
# Stage 9 is the slowest thing here that is not a build, so it can be turned
# off while iterating locally. It defaults to running: it is a regression test,
# and a regression test nobody runs is not one.
SKIP_REAPPLY_CHECK="${SKIP_REAPPLY_CHECK:-false}"

usage() {
  cat <<EOF
usage: PROJECT_ID=<project> tests/integration/run.sh [--dry-run]

  --dry-run   print every stage and the commands it would run, and touch
              nothing in GCP. Useful for reviewing what a run does to a
              project before pointing it at one.

Configuration is read from the environment; see tests/integration/README.md.
SKIP_REAPPLY_CHECK=true drops the second terraform apply in stage 8, which is
worth a few minutes when iterating locally.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) export DRY_RUN=true ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
  shift
done

require_project
require_terraform

OPERATOR_PRINCIPAL="$(operator_principal)"
# Rendered outside the repository: it carries the resolved project id and
# operator identity, and neither belongs in a commit.
TFVARS="$(mktemp -t bqpii-integration-XXXXXX.tfvars)"

# Releasing the lock has to survive a failed stage, so it hangs off EXIT. The
# trap is armed before the lock is taken: lock_release ignores a lock this run
# does not hold, so arming it early only closes the window between acquiring
# the lock and returning from the call.
cleanup() {
  local status=$?
  rm -f "${TFVARS}" 2>/dev/null || true
  lock_release || true
  exit "${status}"
}
trap cleanup EXIT

hdr "bq-pii-classifier integration test"
echo "  Project    ${PROJECT_ID}"
echo "  Region     ${COMPUTE_REGION} (data: ${DATA_REGION})"
echo "  Fixtures   ${TEST_DATASET}"
echo "  Solution   ${SOLUTION_DATASET}"
echo "  Image tag  ${IMAGE_TAG}"
echo "  Operator   ${OPERATOR_PRINCIPAL}"
dry_run && warn "Dry run: nothing below touches GCP"

# ---------------------------------------------------------------------------
# 0. Preconditions
#
# The region is the easy thing to get wrong. COMPUTE_REGION defaults to
# us-central1, while a project is bootstrapped into whatever region its
# operator picked, and the two regional resources this harness depends on are
# created there. Without this check a mismatch surfaces eight minutes later as
# a Cloud Build "repository not found", which points at nothing useful. Two
# describes up front turn that into an immediate error that names the region.
#
# Checked before the lock is taken: a misconfigured run should not make
# everyone else queue behind it.
# ---------------------------------------------------------------------------
check_preconditions() {
  if dry_run; then
    dry_note "verify the Artifact Registry repository and state bucket exist in ${COMPUTE_REGION}"
    return 0
  fi

  gcloud artifacts repositories describe "${DOCKER_REPO_NAME}" \
    --project="${PROJECT_ID}" --location="${COMPUTE_REGION}" >/dev/null 2>&1 \
    || die "no Artifact Registry repository '${DOCKER_REPO_NAME}' in ${COMPUTE_REGION} of ${PROJECT_ID}.
     COMPUTE_REGION is currently ${COMPUTE_REGION}. Set it to the region this project was
     bootstrapped in, or run tests/integration/bootstrap.sh to create the repository."

  local location
  location="$(gcloud storage buckets describe "${BUCKET}" --format='value(location)' 2>/dev/null)" \
    || die "no Terraform state bucket at ${BUCKET}. Run tests/integration/bootstrap.sh first."

  # GCS reports the location upper case, so fold both sides before comparing.
  if [[ "${location,,}" != "${COMPUTE_REGION,,}" ]]; then
    die "state bucket ${BUCKET} is in ${location,,}, but COMPUTE_REGION is ${COMPUTE_REGION}.
     Set COMPUTE_REGION=${location,,} to match the project."
  fi

  ok "Artifact Registry repository and state bucket present in ${COMPUTE_REGION}"
}
check_preconditions

# ---------------------------------------------------------------------------
# 1. Lock
# ---------------------------------------------------------------------------
hdr "1/9  Acquiring the integration lock"
lock_acquire

# ---------------------------------------------------------------------------
# 2. Images
#
# Built in Cloud Build, so the harness needs no local Docker, JDK or Maven.
# The image tag defaults to the short git SHA, which keeps two branches testing
# at the same time from overwriting each other's images and makes a deployed
# revision traceable to a commit.
#
# --service-account and regional user-owned log buckets are both needed where
# constraints/iam.automaticIamGrantsForDefaultServiceAccounts is enforced: the
# Compute Engine default service account is then unable to push images or write
# build logs. bootstrap.sh creates the build account these flags name.
# ---------------------------------------------------------------------------
hdr "2/9  Building service images (tag ${IMAGE_TAG})"
echo "  ${TAGGING_DISPATCHER_IMAGE}"
echo "  ${INSPECTION_DISPATCHER_IMAGE}"
echo "  ${INSPECTOR_IMAGE}"
echo "  ${TAGGER_IMAGE}"

(
  cd "${REPO_DIR}/services"
  run_cmd gcloud builds submit \
    --project="${PROJECT_ID}" \
    --region="${COMPUTE_REGION}" \
    --config=cloudbuild_deploy_all_services.yaml \
    --service-account="projects/${PROJECT_ID}/serviceAccounts/${BUILD_SA_EMAIL}" \
    --default-buckets-behavior=regional-user-owned-bucket \
    --timeout="${BUILD_TIMEOUT}" \
    --substitutions="_TAGGING_DISPATCHER_IMAGE=${TAGGING_DISPATCHER_IMAGE},_TAGGER_IMAGE=${TAGGER_IMAGE},_INSPECTION_DISPATCHER_IMAGE=${INSPECTION_DISPATCHER_IMAGE},_INSPECTOR_IMAGE=${INSPECTOR_IMAGE}"
)
dry_run || ok "Images built"

# ---------------------------------------------------------------------------
# 3. Fixtures
#
# seed.sh re-creates the tables and then verifies they came back with no tags
# and no PII labels, so everything asserted in stage 7 was applied by this run.
# DRY_RUN is exported, so the nested script prints its own plan.
# ---------------------------------------------------------------------------
hdr "3/9  Resetting the fixtures"
"${INTEGRATION_DIR}/fixtures/seed.sh"

# ---------------------------------------------------------------------------
# 4. Deploy
# ---------------------------------------------------------------------------
hdr "4/9  Deploying with Terraform"

log "Rendering tfvars"
sed \
  -e "s|__PROJECT_ID__|${PROJECT_ID}|g" \
  -e "s|__COMPUTE_REGION__|${COMPUTE_REGION}|g" \
  -e "s|__DATA_REGION__|${DATA_REGION}|g" \
  -e "s|__SOLUTION_DATASET__|${SOLUTION_DATASET}|g" \
  -e "s|__TEST_DATASET__|${TEST_DATASET}|g" \
  -e "s|__TF_SA__|${TF_SA}|g" \
  -e "s|__OPERATOR_PRINCIPAL__|${OPERATOR_PRINCIPAL}|g" \
  -e "s|__IMAGE_TAG__|${IMAGE_TAG}|g" \
  "${INTEGRATION_DIR}/integration.tfvars.tpl" > "${TFVARS}"
ok "Rendered ${TFVARS}"

# Terraform cannot update a paused Cloud Scheduler job, and this harness leaves
# every job paused, so anything left over from the last run has to be resumed
# before the apply can touch it.
#
# scripts/schedulers_action.sh does nearly this, but it never passes
# --location, so it cannot address a regional job, and it aborts on the first
# job that has already been deleted. Reimplemented here rather than changing a
# script the published deployment guide tells users to run.
scheduler_action() {
  local action="$1" job
  if dry_run; then
    dry_note "${action} every Cloud Scheduler job in ${COMPUTE_REGION}"
    return 0
  fi
  for job in $(gcloud scheduler jobs list --project="${PROJECT_ID}" \
                 --location="${COMPUTE_REGION}" --format="value(ID)" 2>/dev/null); do
    gcloud scheduler jobs "${action}" "${job}" \
      --project="${PROJECT_ID}" --location="${COMPUTE_REGION}" --quiet >/dev/null 2>&1 || true
    echo "    ${action} ${job}"
  done
}

log "Resuming existing schedulers so Terraform can update them"
scheduler_action resume

# Terraform impersonates TF_SA (see terraform/main.tf), so the caller's
# credentials only need serviceAccountTokenCreator on it.
(
  cd "${REPO_DIR}/terraform"
  run_cmd terraform init -input=false -reconfigure \
    -backend-config="bucket=${BUCKET_NAME}" \
    -backend-config="prefix=terraform-state"
  run_cmd terraform apply -input=false -auto-approve -var-file="${TFVARS}"
)

log "Pausing schedulers again; the next stage triggers one on demand"
scheduler_action pause
dry_run || ok "Deployed"

# ---------------------------------------------------------------------------
# 5. Trigger
#
# Cloud Run ingress is internal, so the services cannot be called from here.
# The scheduler job runs inside the perimeter and is the only reachable entry
# point into a run.
# ---------------------------------------------------------------------------
hdr "5/9  Triggering an inspection run"

START_TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
run_cmd gcloud scheduler jobs resume "${INSPECTION_SCHEDULER}" \
  --project="${PROJECT_ID}" --location="${COMPUTE_REGION}" --quiet
run_cmd gcloud scheduler jobs run "${INSPECTION_SCHEDULER}" \
  --project="${PROJECT_ID}" --location="${COMPUTE_REGION}" --quiet
run_cmd gcloud scheduler jobs pause "${INSPECTION_SCHEDULER}" \
  --project="${PROJECT_ID}" --location="${COMPUTE_REGION}" --quiet
dry_run || ok "Inspection scheduler fired at ${START_TS}"

# ---------------------------------------------------------------------------
# 6. Wait
#
# Progress is tracked through Cloud Logging, never through the solution's own
# BigQuery monitoring views.
#
# Those views are fed by a log sink, and for roughly the first ten minutes
# after a fresh terraform apply the sink silently drops entries: its unique
# writer identity does not yet have the dataset grant Terraform creates
# alongside it. Measured on a real deployment, a run started 3 minutes after an
# apply exported 34 of 87 log entries and never recovered the rest, while a run
# 14 minutes after an apply exported 87 of 87. Nothing is logged when entries
# are dropped, so v_run_summary_counts simply reports dispatched = NULL and a
# run that never completes, even though every table was in fact tagged
# correctly.
#
# Since stage 4 always applies immediately before this, a run started here is
# always inside that window. Gating on Cloud Logging makes the test immune to
# it. The gap is still measured and reported as a warning, because it is worth
# knowing about and is a pre-existing defect rather than a regression a pull
# request introduced.
# ---------------------------------------------------------------------------
hdr "6/9  Waiting for the run to finish"

# Read the project's logs. $1 is a Cloud Logging filter, $2 a result limit and
# $3 a gcloud format expression.
#
# Retried through retry(), which also means stderr is no longer thrown away:
# it is reported if every attempt fails, and a failure is non-zero rather than
# an empty read. Every call site below must therefore handle the status, and
# none of them may treat "the query failed" as "there was nothing to find" -
# for the error check at the end of this stage those are opposite verdicts.
read_logs() {
  retry gcloud logging read "$1" --project="${PROJECT_ID}" \
    --limit="${2:-1000}" --freshness=2h --format="${3:-value(insertId)}"
}

if dry_run; then
  dry_note "poll DISPATCHED_REQUESTS_LOG entries until the dispatcher publishes its table list"
  dry_note "poll TRACKER_LOG END entries from ${TAGGER_SERVICE} until every dispatched table is tagged"
  dry_note "give up after ${POLL_TIMEOUT_SECONDS}s, polling every ${POLL_INTERVAL_SECONDS}s"
  RUN_ID="<dry-run>"
else
  DISPATCH_FILTER="jsonPayload.global_app_log=\"DISPATCHED_REQUESTS_LOG\" AND timestamp>=\"${START_TS}\""

  log "Waiting for the dispatcher to publish its table list"
  deadline=$(( $(date +%s) + POLL_TIMEOUT_SECONDS ))
  while true; do
    dispatched_rows="$(read_logs "${DISPATCH_FILTER}" 200 \
      'value(jsonPayload.global_run_id,jsonPayload.dispatched_tablespec_table)')" \
      || die "Stage 6: could not read the dispatcher's log entries from Cloud Logging.
     filter: ${DISPATCH_FILTER}"
    if [[ -n "${dispatched_rows}" ]]; then
      RUN_ID="$(awk '{print $1}' <<<"${dispatched_rows}" | sort -u | tail -n 1)"
      break
    fi
    (( $(date +%s) < deadline )) || die "Timed out waiting for the dispatcher to run"
    sleep "${POLL_INTERVAL_SECONDS}"
  done

  DISPATCHED_TABLES="$(awk -v r="${RUN_ID}" '$1 == r {print $2}' <<<"${dispatched_rows}" | sort -u)"
  EXPECTED_TABLES="$(grep -c . <<<"${DISPATCHED_TABLES}")"
  ok "Run ${RUN_ID} dispatched ${EXPECTED_TABLES} table(s): $(tr '\n' ' ' <<<"${DISPATCHED_TABLES}")"

  TAGGER_END_FILTER="jsonPayload.global_app_log=\"TRACKER_LOG\"
    AND jsonPayload.function_lifecycle_event=\"END\"
    AND resource.labels.service_name=\"${TAGGER_SERVICE}\"
    AND jsonPayload.global_run_id=\"${RUN_ID}\""

  log "Waiting for the Tagger to finish all ${EXPECTED_TABLES} table(s)"
  while true; do
    # Read first, count second. Counting inside the pipe would fold a failed
    # query into a count of zero and poll on against a run that had already
    # finished, until the timeout.
    tagger_ends="$(read_logs "${TAGGER_END_FILTER}" 200 'value(jsonPayload.global_tracker)')" \
      || die "Stage 6: could not read the Tagger's completion entries from Cloud Logging.
     filter: ${TAGGER_END_FILTER}"
    completed="$(sort -u <<<"${tagger_ends}" | grep -c . || true)"
    printf '    tagger completed %s/%s\n' "${completed}" "${EXPECTED_TABLES}"
    (( completed >= EXPECTED_TABLES )) && break
    (( $(date +%s) < deadline )) \
      || die "Timed out after ${POLL_TIMEOUT_SECONDS}s with ${completed}/${EXPECTED_TABLES} tables tagged"
    sleep "${POLL_INTERVAL_SECONDS}"
  done
  ok "Run ${RUN_ID} finished"

  # Measure the known sink gap and report it. Never gate on it: it is a
  # pre-existing defect, not something a pull request introduced.
  #
  # Every branch below says something. An earlier version only spoke up when
  # it could prove a gap, which meant silence covered both "the sink is
  # healthy" and "the measurement failed", and on the first live run it was
  # the second. Cloud Logging had not yet indexed the entries this query
  # matches, so `emitted` was 0, `0 -lt 0` was false, and the run reported
  # nothing while the sink had in fact dropped 70 of 87 entries.
  report_log_sink_gap() {
    local emitted exported

    # The entries are written by the run that just finished, but they become
    # queryable a little later. Give them a bounded chance to appear rather
    # than reporting an empty read as a clean bill of health.
    local emitted_filter="jsonPayload.global_app=\"bq-pii-classifier\" AND timestamp>=\"${START_TS}\""
    local emitted_rows

    for _ in 1 2 3 4 5 6; do
      # The one read that warns instead of dying. This whole function is a
      # measurement that must never gate the run, so a read it cannot complete
      # is a measurement it cannot make - which is exactly what the branch
      # below already reports. Dying here would turn the warning into a gate.
      if ! emitted_rows="$(read_logs "${emitted_filter}" 1000 'value(insertId)')"; then
        warn "Could not measure the log sink gap: Cloud Logging could not be read."
        warn "  This says nothing about the sink; the run itself was verified above."
        return 0
      fi
      emitted="$(grep -c . <<<"${emitted_rows}" || true)"
      (( emitted > 0 )) && break
      sleep 15
    done

    if (( emitted == 0 )); then
      warn "Could not measure the log sink gap: Cloud Logging returned no entries for this run."
      warn "  This says nothing about the sink; the run itself was verified above."
      return 0
    fi

    if ! exported="$(bq_query "
      SELECT COUNT(*) FROM \`${PROJECT_ID}.${SOLUTION_DATASET}.run_googleapis_com_stdout\`
      WHERE timestamp >= TIMESTAMP('${START_TS}')
    " 2>/dev/null | tr -d '\r')" || [[ -z "${exported}" ]]; then
      warn "The log sink has exported nothing yet: ${SOLUTION_DATASET}.run_googleapis_com_stdout"
      warn "  is not queryable, so all ${emitted} entries are missing from the monitoring views."
      return 0
    fi

    if (( exported < emitted )); then
      warn "Log sink dropped $(( emitted - exported )) of ${emitted} entries for this run."
      warn "  The BigQuery monitoring views are incomplete. This is the known post-apply sink"
      warn "  gap, not a regression: the run completed and was verified through Cloud Logging."
    else
      ok "Log sink exported ${exported}/${emitted} entries"
    fi
  }
  report_log_sink_gap

  # The read whose status matters most. "No rows" is how this stage clears a
  # run of errors, so a query that failed must never reach that conclusion: an
  # unreadable log says nothing about whether the run raised anything.
  log "Checking the run reported no errors"
  for log_type in NON_RETRYABLE_EXCEPTIONS_LOG FAILED_DISPATCHED_REQUESTS_LOG; do
    error_filter="jsonPayload.global_app_log=\"${log_type}\" AND timestamp>=\"${START_TS}\""
    hits="$(read_logs "${error_filter}" 100 'value(jsonPayload.global_msg)')" \
      || die "Stage 6: could not read ${log_type} entries, so this run cannot be cleared of errors.
     filter: ${error_filter}"
    if [[ -n "${hits}" ]]; then
      echo "${hits}"
      die "${log_type} entries present in run ${RUN_ID}"
    fi
    ok "No ${log_type} entries"
  done
fi

# ---------------------------------------------------------------------------
# 7. Assertions
# ---------------------------------------------------------------------------
hdr "7/9  Asserting the outcome"

if dry_run; then
  dry_note "python3 lib/assert_tags.py (policy tags and resource labels against expectations.json)"
  dry_note "query ${TEST_DATASET} as ${TEST_READER_SA} and require a policy-tag denial on the PII column"
else
  python3 "${INTEGRATION_DIR}/lib/assert_tags.py" || die "Tag and label assertions failed"

  # The assertion that matters most: tags are worth nothing unless BigQuery
  # enforces them. The test reader holds bigquery.dataViewer but not
  # datacatalog.categoryFineGrainedReader, so it must be refused the tagged
  # column and served the untagged one.
  log "Asserting column-level access control"
  read -r AC_TABLE AC_DENIED AC_ALLOWED <<<"$(python3 -c '
import json, sys
ac = json.load(open(sys.argv[1]))["access_control"]
print(ac["table"], ac["denied_column"], ac["allowed_column"])
' "${INTEGRATION_DIR}/expectations.json")"

  READER_TOKEN="$(gcloud auth print-access-token \
    --impersonate-service-account="${TEST_READER_SA_EMAIL}" 2>/dev/null)" \
    || die "Could not impersonate ${TEST_READER_SA_EMAIL}"

  # Print "OK" when the query succeeds, otherwise the API's error reason. The
  # BigQuery REST API is used directly rather than bq, because bq would reuse
  # the caller's own credentials.
  query_as_reader() {
    local sql="$1" body response
    body="$(python3 -c '
import json, sys
print(json.dumps({"query": sys.argv[1], "useLegacySql": False, "location": sys.argv[2]}))
' "${sql}" "${DATA_REGION}")"
    response="$(curl -s -X POST \
      -H "Authorization: Bearer ${READER_TOKEN}" \
      -H "Content-Type: application/json" \
      -d "${body}" \
      "https://bigquery.googleapis.com/bigquery/v2/projects/${PROJECT_ID}/queries")"
    python3 -c '
import json, sys
d = json.loads(sys.stdin.read())
err = d.get("error") or (d.get("status") or {}).get("errorResult")
if not err:
    print("OK")
else:
    # The reason lives on the nested errors[] entry, not the envelope.
    reason = err.get("reason") or (err.get("errors") or [{}])[0].get("reason", "error")
    print(reason + ": " + err.get("message", "").replace("\n", " ")[:200])
' <<<"${response}"
  }

  denied_result="$(query_as_reader \
    "SELECT ${AC_DENIED} FROM \`${PROJECT_ID}.${TEST_DATASET}.${AC_TABLE}\` LIMIT 1")"
  if [[ "${denied_result}" == "OK" ]]; then
    die "Access control NOT enforced: the reader could select ${AC_TABLE}.${AC_DENIED}"
  fi
  # Any denial is not good enough. A reader missing bigquery.dataViewer would
  # also be refused, and the test would pass while proving nothing about policy
  # tags, so require the refusal to name one.
  if [[ "${denied_result}" != *"policy tag"* ]]; then
    die "Reader was denied on ${AC_TABLE}.${AC_DENIED}, but not because of a policy tag: ${denied_result}"
  fi
  ok "Reader denied on ${AC_TABLE}.${AC_DENIED} by policy tag (${denied_result%%:*})"

  allowed_result="$(query_as_reader \
    "SELECT ${AC_ALLOWED} FROM \`${PROJECT_ID}.${TEST_DATASET}.${AC_TABLE}\` LIMIT 1")"
  if [[ "${allowed_result}" != "OK" ]]; then
    die "Reader should be allowed on ${AC_TABLE}.${AC_ALLOWED} but got: ${allowed_result}"
  fi
  ok "Reader allowed on ${AC_TABLE}.${AC_ALLOWED}"
fi

# ---------------------------------------------------------------------------
# 8. Schema drift
#
# Two tables in the solution's dataset are written by a Google service and grow
# columns on their own: DLP extends standard_dlp_results as it learns to
# describe new kinds of content, and the Cloud Logging sink extends
# run_googleapis_com_stdout whenever a service emits a jsonPayload field it has
# not seen before.
#
# Terraform owns both schemas, so a column the live table has and the
# checked-in JSON does not is a column the next apply plans to drop. Dropping a
# BigQuery column is a ForceNew change: with deletion_protection on the apply
# fails, and with it off the table is destroyed and recreated and the data in
# it is gone.
#
# Neither of those failures tells an operator what to do about it. This one
# does, which is why it runs before the apply in stage 9 rather than after.
#
# The two tables differ in whose job the fix is. The DLP field set is Google's
# to decide, so the answer there is to regenerate the file. The logging fields
# come from this repository, so the answer there is that whoever added the
# structured-logging field should have updated the schema in the same change.
# ---------------------------------------------------------------------------
hdr "8/9  Checking the checked-in schemas against the live tables"

if dry_run; then
  dry_note "python3 lib/assert_schemas.py (live schemas vs terraform/modules/bigquery/schema/*.json)"
else
  python3 "${INTEGRATION_DIR}/lib/assert_schemas.py" \
    || die "Checked-in BigQuery schemas have drifted from the live tables (see above)"
fi

# ---------------------------------------------------------------------------
# 9. Re-apply
#
# Everything above proves a fresh run works. This proves the next one does not
# take the previous one's data with it.
#
# DLP does not just write rows into standard_dlp_results, it extends the
# table's schema as it goes, adding nested fields under
# location.content_locations whenever the service learns to describe another
# kind of content. Terraform used to read those extra columns as drift and
# plan to remove them, and removing a BigQuery column is a ForceNew change:
# the table was destroyed and recreated, and every accumulated finding went
# with it. modules/bigquery/main.tf now carries ignore_changes = [schema] on
# that resource; this stage is what keeps it there.
#
# creationTime is the signal. A recreated table gets a new one, no matter what
# the row count says, so that is the assertion that matters. The row count is
# checked as well because it is what a reader actually cares about losing.
#
# Deliberately not an assertion about an empty plan. random_id.run_id in
# modules/bq-remote-function uses keepers = { timestamp = timestamp() }, so it
# changes on every single apply and cascades into the source zip and the
# BigQuery deploy job. Three or four resources are replaced on every run, and
# that is correct. Only the DLP results table is asserted on.
#
# That churn is also why the stage costs a few minutes, and why
# SKIP_REAPPLY_CHECK=true exists.
#
# Stage 8 runs first on purpose. The failure this stage reports is accurate but
# unhelpful on its own, and with deletion_protection on it does not even get
# that far - the apply fails on the protection instead. Stage 8 turns both into
# a message that names the fields to add.
# ---------------------------------------------------------------------------
hdr "9/9  Re-applying to prove the DLP results table survives"

DLP_TABLE_FQN="${PROJECT_ID}:${SOLUTION_DATASET}.${DLP_RESULTS_TABLE}"

# creationTime as BigQuery reports it, in epoch milliseconds. Retried for the
# same reason as the log reads, and non-zero on failure so the caller cannot
# read a failed describe as a missing table.
dlp_table_creation_time() {
  retry bq --project_id="${PROJECT_ID}" --location="${DATA_REGION}" \
    show --format=json "${DLP_TABLE_FQN}" \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["creationTime"])'
}

dlp_table_row_count() {
  bq_query "SELECT COUNT(*) FROM \`${PROJECT_ID}.${SOLUTION_DATASET}.${DLP_RESULTS_TABLE}\`" \
    | tr -d '\r'
}

if [[ "${SKIP_REAPPLY_CHECK}" == "true" ]]; then
  warn "Skipped: SKIP_REAPPLY_CHECK=true. Nothing here has checked that a second"
  warn "  terraform apply preserves ${SOLUTION_DATASET}.${DLP_RESULTS_TABLE}."
elif dry_run; then
  dry_note "read creationTime and row count of ${SOLUTION_DATASET}.${DLP_RESULTS_TABLE}"
  dry_note "resume the schedulers, terraform apply a second time with the same tfvars, pause them again"
  dry_note "require creationTime to be unchanged and the row count not to have fallen"
else
  BEFORE_CREATED="$(dlp_table_creation_time)" \
    || die "Could not read ${DLP_TABLE_FQN}. Stage 4 should have created it."
  BEFORE_ROWS="$(dlp_table_row_count)" || BEFORE_ROWS=""
  [[ "${BEFORE_ROWS}" =~ ^[0-9]+$ ]] \
    || die "Could not count the rows in ${DLP_TABLE_FQN} (got '${BEFORE_ROWS}')"
  log "Before: creationTime=${BEFORE_CREATED} rows=${BEFORE_ROWS}"

  # Worth saying out loud. The creationTime assertion stands on its own, but
  # with no findings in the table a reader could mistake this stage for proof
  # that no data was lost, and there was none to lose.
  if (( BEFORE_ROWS == 0 )); then
    warn "${DLP_RESULTS_TABLE} is empty, so the row-count half of this check proves nothing."
    warn "  The creationTime assertion below still holds."
  fi

  # Same reason as stage 4: Terraform cannot update a paused Cloud Scheduler
  # job, and stages 4 and 5 both leave them paused.
  log "Resuming existing schedulers so Terraform can update them"
  scheduler_action resume

  log "Applying a second time with the same tfvars"
  REAPPLY_STATUS=0
  (
    cd "${REPO_DIR}/terraform"
    terraform apply -input=false -auto-approve -var-file="${TFVARS}"
  ) || REAPPLY_STATUS=$?

  log "Pausing schedulers again"
  scheduler_action pause

  # A failed apply is the other face of the same bug. With
  # terraform_data_deletion_protection = true, which is what both example
  # tfvars set, Terraform is refused the destroy and the upgrade breaks
  # instead of the data disappearing.
  if (( REAPPLY_STATUS != 0 )); then
    die "The second terraform apply failed (exit ${REAPPLY_STATUS}).
     If it was refused the destruction of ${SOLUTION_DATASET}.${DLP_RESULTS_TABLE}, this is
     that bug wearing its other face: Terraform planned to replace the table rather than
     leave the columns DLP added to it alone."
  fi

  AFTER_CREATED="$(dlp_table_creation_time)" \
    || die "${DLP_TABLE_FQN} is gone after the second apply. Terraform destroyed it."
  AFTER_ROWS="$(dlp_table_row_count)" || AFTER_ROWS=""
  [[ "${AFTER_ROWS}" =~ ^[0-9]+$ ]] \
    || die "Could not count the rows in ${DLP_TABLE_FQN} after the apply (got '${AFTER_ROWS}')"
  log "After:  creationTime=${AFTER_CREATED} rows=${AFTER_ROWS}"

  if [[ "${AFTER_CREATED}" != "${BEFORE_CREATED}" ]]; then
    die "${SOLUTION_DATASET}.${DLP_RESULTS_TABLE} was destroyed and recreated by the second apply.
     creationTime ${BEFORE_CREATED} -> ${AFTER_CREATED}, rows ${BEFORE_ROWS} -> ${AFTER_ROWS}.
     Every DLP finding the table held is gone, and with it the inspection history the
     Tagger and docs/common-reporting.md read.
     DLP extends this table's schema at runtime, so terraform/modules/bigquery/main.tf has
     to keep lifecycle { ignore_changes = [schema] } on standard_dlp_results_table."
  fi

  if (( AFTER_ROWS < BEFORE_ROWS )); then
    die "${SOLUTION_DATASET}.${DLP_RESULTS_TABLE} kept its creationTime (${AFTER_CREATED}) but lost rows
     across the second apply: ${BEFORE_ROWS} -> ${AFTER_ROWS}."
  fi

  ok "DLP results table survived: creationTime ${AFTER_CREATED} unchanged, rows ${BEFORE_ROWS} -> ${AFTER_ROWS}"
fi

# The lock is released by the EXIT trap, including on every failure above.
if dry_run; then
  hdr "DRY RUN COMPLETE"
  echo "  No GCP resource was read or written."
else
  hdr "INTEGRATION TEST PASSED"
  echo "  project   ${PROJECT_ID}"
  echo "  run_id    ${RUN_ID}"
  echo "  image tag ${IMAGE_TAG}"
fi
