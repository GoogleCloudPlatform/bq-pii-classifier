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
# Creates, or resets, the synthetic PII fixtures the integration test asserts
# against.
#
#     PROJECT_ID=<project> tests/integration/fixtures/seed.sh
#
# Run before every integration run, not just the first. Re-creating the tables
# is what makes the test meaningful in a shared, long lived environment:
# CREATE OR REPLACE TABLE builds a new table, so the policy tags and resource
# labels the previous run's deployment applied are gone, and anything found
# afterwards was applied by the run under test. Without the reset, a broken
# build would still "pass" on tags inherited from the last good one.
#
# That reset behavior is the assumption the whole design rests on, so it is
# verified rather than trusted: lib/assert_tags.py --clean-slate re-reads every
# table below and fails the run if any tag or PII label survived.
#
# The fixtures are deliberately small (200 rows per table) so a DLP inspection
# costs cents, and deliberately include negative controls. A test that only
# checks "the email column got tagged" still passes when the solution tags
# every column, so orders/* must come back with nothing on it at all.
#

# shellcheck source=tests/integration/lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
require_project

hdr "Seeding fixtures into ${PROJECT_ID}:${TEST_DATASET}"

if dry_run; then
  dry_note "create dataset ${PROJECT_ID}:${TEST_DATASET} in ${DATA_REGION} if absent"
  dry_note "CREATE OR REPLACE TABLE customers, employees, freetext, orders (200 rows each)"
  dry_note "assert the re-created tables carry no policy tags and no PII labels"
  exit 0
fi

if bq --project_id="${PROJECT_ID}" show --dataset "${PROJECT_ID}:${TEST_DATASET}" >/dev/null 2>&1; then
  ok "Dataset ${TEST_DATASET} already exists"
else
  log "Creating dataset ${TEST_DATASET} in ${DATA_REGION}"
  bq --project_id="${PROJECT_ID}" mk --dataset \
    --location="${DATA_REGION}" \
    --description="Synthetic PII fixtures for bq-pii-classifier integration tests" \
    "${PROJECT_ID}:${TEST_DATASET}"
  ok "Dataset created"
fi

run_sql() {
  bq --project_id="${PROJECT_ID}" --location="${DATA_REGION}" query \
    --nouse_legacy_sql --quiet --dataset_id="${PROJECT_ID}:${TEST_DATASET}" "$1" >/dev/null
}

# --- customers: one column per expected info type --------------------------
log "Creating customers (email, phone, payment method, plus untagged columns)"
run_sql "$(cat <<'SQL'
CREATE OR REPLACE TABLE customers AS
SELECT
  n AS customer_id,
  FORMAT('%s.%s%d@%s',
    ['james','maria','chen','fatima','olek','priya','diego','anna'][OFFSET(MOD(n, 8))],
    ['smith','garcia','wang','hassan','nowak','patel','rojas','muller'][OFFSET(MOD(n, 8))],
    n,
    ['gmail.com','outlook.com','yahoo.com','example.org'][OFFSET(MOD(n, 4))]
  ) AS email_address,
  FORMAT('+1-%s-%03d-%04d',
    ['415','212','312','617'][OFFSET(MOD(n, 4))],
    362 + MOD(n, 300),
    1000 + MOD(n * 7, 8000)
  ) AS phone_number,
  ['Credit Card','Debit Card'][OFFSET(MOD(n, 2))] AS payment_method,
  DATE_ADD(DATE '2023-01-01', INTERVAL MOD(n, 365) DAY) AS signup_date
FROM UNNEST(GENERATE_ARRAY(1, 200)) AS n
SQL
)"
ok "customers"

# --- employees: exercises the custom-regex info type -----------------------
log "Creating employees (custom regex info type)"
run_sql "$(cat <<'SQL'
CREATE OR REPLACE TABLE employees AS
SELECT
  n AS row_id,
  FORMAT('EMP-%06d', 100000 + n) AS employee_code,
  ['Engineering','Finance','Marketing','Support'][OFFSET(MOD(n, 4))] AS department
FROM UNNEST(GENERATE_ARRAY(1, 200)) AS n
SQL
)"
ok "employees"

# --- freetext: two info types in one column must resolve to MIXED ----------
log "Creating freetext (email and phone in one column -> MIXED)"
run_sql "$(cat <<'SQL'
CREATE OR REPLACE TABLE freetext AS
SELECT
  n AS note_id,
  FORMAT('Customer %s.%s%d@%s called from +1-%s-%03d-%04d regarding their account.',
    ['james','maria','chen','fatima','olek','priya','diego','anna'][OFFSET(MOD(n, 8))],
    ['smith','garcia','wang','hassan','nowak','patel','rojas','muller'][OFFSET(MOD(n, 8))],
    n,
    ['gmail.com','outlook.com','yahoo.com','example.org'][OFFSET(MOD(n, 4))],
    ['415','212','312','617'][OFFSET(MOD(n, 4))],
    362 + MOD(n, 300),
    1000 + MOD(n * 7, 8000)
  ) AS notes
FROM UNNEST(GENERATE_ARRAY(1, 200)) AS n
SQL
)"
ok "freetext"

# --- orders: negative control, must come back completely untagged ----------
log "Creating orders (negative control, no PII)"
run_sql "$(cat <<'SQL'
CREATE OR REPLACE TABLE orders AS
SELECT
  n AS order_id,
  ['Widget','Gadget','Sprocket','Flange'][OFFSET(MOD(n, 4))] AS product_name,
  1 + MOD(n, 9) AS quantity,
  ROUND(10 + MOD(n * 13, 500) + 0.99, 2) AS unit_price,
  DATE_ADD(DATE '2024-01-01', INTERVAL MOD(n, 300) DAY) AS order_date
FROM UNNEST(GENERATE_ARRAY(1, 200)) AS n
SQL
)"
ok "orders"

log "Verifying the reset actually cleared the previous run's tags and labels"
python3 "${INTEGRATION_DIR}/lib/assert_tags.py" --clean-slate \
  || die "Fixtures were not reset to a clean slate; a pass would not prove anything"

ok "Fixtures ready in ${PROJECT_ID}:${TEST_DATASET}"
