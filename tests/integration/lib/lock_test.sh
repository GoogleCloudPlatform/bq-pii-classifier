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
# Offline unit test for lib/lock.sh.
#
#     tests/integration/lib/lock_test.sh
#
# The lock's correctness is the part of this harness that is hardest to check
# by running it once against a real project: contention, expiry and a stolen
# lock are exactly the cases a happy-path run never reaches. So the three GCS
# primitives are redefined against a temp directory and the logic above them is
# exercised with no credentials and no network.
#
# The stub models the semantics of the GCS calls, not their atomicity; these
# tests are single threaded, so create-if-absent is just a file existence
# check.
#

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=tests/integration/lib/common.sh
source "${HERE}/common.sh"

export LOCK_URI="stub://integration.lock"
# shellcheck source=tests/integration/lib/lock.sh
source "${HERE}/lock.sh"

STUB_DIR="$(mktemp -d)"
STUB_FILE="${STUB_DIR}/integration.lock"
# GCS hands every created object a generation number and never reuses one, so
# the stub keeps a counter alongside the body.
STUB_GENERATION_FILE="${STUB_DIR}/generation"
trap 'rm -rf "${STUB_DIR}"' EXIT

# Advance the stub's generation counter, as a create does in GCS.
_stub_new_generation() {
  local current
  current="$(cat "${STUB_GENERATION_FILE}" 2>/dev/null || echo 0)"
  printf '%s\n' "$(( current + 1 ))" >"${STUB_GENERATION_FILE}"
}

_lock_put_if_absent() {
  if [[ -e "${STUB_FILE}" ]]; then
    return 1
  fi
  cp "$1" "${STUB_FILE}"
  _stub_new_generation
}

_lock_get() {
  if [[ ! -e "${STUB_FILE}" ]]; then
    return 1
  fi
  cat "${STUB_FILE}"
}

_lock_generation() {
  if [[ ! -e "${STUB_FILE}" ]]; then
    return 1
  fi
  cat "${STUB_GENERATION_FILE}"
}

_lock_delete() {
  if [[ ! -e "${STUB_FILE}" ]] || [[ "$(cat "${STUB_GENERATION_FILE}")" != "$1" ]]; then
    return 1
  fi
  rm -f "${STUB_FILE}"
}

FAILURES=0

# Report one assertion. $1 is the description, $2 the expected value and $3 the
# value under test.
expect_eq() {
  local what="$1" want="$2" got="$3"
  if [[ "${want}" == "${got}" ]]; then
    printf '  %spass%s %s\n' "${_c_green}" "${_c_reset}" "${what}"
  else
    printf '  %sFAIL%s %s: expected %q, got %q\n' \
      "${_c_red}" "${_c_reset}" "${what}" "${want}" "${got}"
    FAILURES=$(( FAILURES + 1 ))
  fi
}

# Write a lock body directly into the stub, bypassing lock_acquire, so a test
# can plant a holder of any age. $1 holder, $2 age in seconds.
plant_lock() {
  local holder="$1" age_seconds="$2"
  cat >"${STUB_FILE}" <<EOF
holder=${holder}
origin=planted-by-lock_test
acquired_at=$(date -u -d "${age_seconds} seconds ago" +%Y-%m-%dT%H:%M:%SZ)
EOF
  _stub_new_generation
}

# The holder currently recorded in the stub, or the empty string when no lock
# is held.
current_holder() {
  [[ -e "${STUB_FILE}" ]] || return 0
  _lock_field holder <"${STUB_FILE}"
}

hdr "lib/lock.sh"

# --- acquire on a free lock ------------------------------------------------
rm -f "${STUB_FILE}"
( LOCK_HOLDER="runner-a" lock_acquire ) >/dev/null
expect_eq "acquire on a free lock records the holder" "runner-a" "$(current_holder)"

# --- a live lock blocks, then times out ------------------------------------
# One poll of 1s against a 1s timeout, so the wait path is actually taken.
plant_lock "runner-a" 10
acquire_status=0
( LOCK_HOLDER="runner-b" LOCK_TIMEOUT_SECONDS=1 LOCK_POLL_SECONDS=1 lock_acquire ) \
  >/dev/null 2>&1 || acquire_status=$?
expect_eq "a live lock blocks a second holder" "1" "${acquire_status}"
expect_eq "a timed out acquire leaves the holder untouched" "runner-a" "$(current_holder)"

# --- a lock past its TTL is stolen -----------------------------------------
plant_lock "runner-a" 7200
( LOCK_HOLDER="runner-b" LOCK_TTL_SECONDS=3600 LOCK_TIMEOUT_SECONDS=30 lock_acquire ) \
  >/dev/null 2>&1
expect_eq "a lock past the TTL is stolen" "runner-b" "$(current_holder)"

# --- a lock with an unreadable body is stolen ------------------------------
printf 'this is not a lock body\n' >"${STUB_FILE}"
_stub_new_generation
( LOCK_HOLDER="runner-c" LOCK_TIMEOUT_SECONDS=30 lock_acquire ) >/dev/null 2>&1
expect_eq "a lock with no parsable timestamp is stolen" "runner-c" "$(current_holder)"

# --- two runs cannot both steal the same expired lock ----------------------
# The dangerous interleaving: both see the expired lock, the first steals and
# takes it, and the second's delete then has to refuse rather than evicting
# the new holder. Replayed here by holding on to the generation the loser read
# before the winner acted.
plant_lock "runner-a" 7200
loser_generation="$(_lock_generation)"
( LOCK_HOLDER="runner-b" LOCK_TTL_SECONDS=3600 LOCK_TIMEOUT_SECONDS=30 lock_acquire ) \
  >/dev/null 2>&1
delete_status=0
_lock_delete "${loser_generation}" || delete_status=$?
expect_eq "a stale generation cannot delete the new lock" "1" "${delete_status}"
expect_eq "the winner of a steal keeps the lock" "runner-b" "$(current_holder)"

# --- release only removes our own lock -------------------------------------
plant_lock "runner-a" 10
( LOCK_HOLDER="runner-b" lock_release ) >/dev/null 2>&1
expect_eq "release by a different holder is refused" "runner-a" "$(current_holder)"

( LOCK_HOLDER="runner-a" lock_release ) >/dev/null
expect_eq "release by the holder removes the lock" "" "$(current_holder)"

# --- release is idempotent --------------------------------------------------
release_status=0
( LOCK_HOLDER="runner-a" lock_release ) >/dev/null 2>&1 || release_status=$?
expect_eq "releasing an absent lock succeeds" "0" "${release_status}"

# --- a dry run never touches the lock --------------------------------------
rm -f "${STUB_FILE}"
( DRY_RUN=true LOCK_HOLDER="runner-a" lock_acquire ) >/dev/null
expect_eq "a dry run does not create the lock" "" "$(current_holder)"

echo
if (( FAILURES > 0 )); then
  die "${FAILURES} lock assertion(s) failed"
fi
ok "All lock assertions passed"
