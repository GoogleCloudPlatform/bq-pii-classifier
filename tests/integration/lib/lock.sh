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
# Advisory lock held for the duration of one integration run.
#
# The integration environment is shared and long lived. Two runs converging it
# at the same time would deploy different image tags over each other and assert
# against a deployment neither of them produced. The lock lives in GCS rather
# than in a GitHub Actions concurrency group, because a developer running the
# harness from a laptop has to be serialized against CI too, and a concurrency
# group only knows about CI.
#
# The atomic primitive is a create-if-absent upload:
#
#     gcloud storage cp <file> gs://<bucket>/locks/integration.lock \
#       --if-generation-match=0
#
# It must be given a real file. Reading the body from stdin ("-") makes gcloud
# ignore the precondition and overwrite an existing lock, which silently
# defeats the whole mechanism, so the body is always written to a temp file.
#
# The three _lock_* primitives are the only code here that talks to GCS. A test
# can source this file, redefine them against a temp directory and exercise the
# acquire, wait, steal and release logic with no credentials and no network;
# lib/lock_test.sh does exactly that.
#
# Requires lib/common.sh to be sourced first.
#

# Lock object. Lives in the Terraform state bucket, which already exists for
# every environment the harness can run against.
export LOCK_URI="${LOCK_URI:-${BUCKET:-gs://unset-bucket}/locks/integration.lock}"

# How long to wait for a busy environment before giving up. A full run is
# roughly 20-30 minutes, so 40 minutes covers one queued run ahead of us.
export LOCK_TIMEOUT_SECONDS="${LOCK_TIMEOUT_SECONDS:-2400}"
export LOCK_POLL_SECONDS="${LOCK_POLL_SECONDS:-20}"

# A lock older than this is considered abandoned and is stolen. A canceled CI
# job never runs its EXIT trap, and without a TTL that wedges the shared
# environment for everyone until a human deletes the object by hand.
export LOCK_TTL_SECONDS="${LOCK_TTL_SECONDS:-3600}"

# Identifies this run in the lock body and decides whether a release is ours.
export LOCK_HOLDER="${LOCK_HOLDER:-$(hostname -s 2>/dev/null || echo host)-$$}"
# Something a human can follow back to the run that is holding the lock: a CI
# run URL in GitHub Actions, the hostname and working directory locally.
export LOCK_ORIGIN="${LOCK_ORIGIN:-$(hostname -f 2>/dev/null || echo unknown):${PWD}}"

# ---------------------------------------------------------------------------
# GCS primitives. Redefine these to test the logic above them.
# ---------------------------------------------------------------------------

# Create the lock object only if it does not exist. Returns non-zero when the
# lock is already held. $1 is a file holding the body.
_lock_put_if_absent() {
  gcloud storage cp "$1" "${LOCK_URI}" --if-generation-match=0 >/dev/null 2>&1
}

# Print the current lock body. Returns non-zero when the lock is absent.
_lock_get() {
  gcloud storage cat "${LOCK_URI}" 2>/dev/null
}

# Print the generation of the current lock object. Returns non-zero when the
# lock is absent. GCS never reuses a generation number, so it identifies one
# particular lock rather than the path.
_lock_generation() {
  gcloud storage objects describe "${LOCK_URI}" --format='value(generation)' 2>/dev/null
}

# Remove the lock object, but only if it is still the generation in $1.
#
# The generation is not optional, and that is the point. An unconditional
# delete makes stealing unsafe: two runs that both see the same expired lock
# would both delete it, the first would create its own, the second's delete
# would then remove that fresh lock, and both would end up believing they own
# the environment. Conditioning on the generation that was read means exactly
# one of them wins and the other loops round to try again.
#
# Returns non-zero when the precondition fails or the object is already gone,
# so callers have to decide what that means. common.sh sets -e, so a caller
# that does not care must say so with `|| true`.
_lock_delete() {
  gcloud storage rm "${LOCK_URI}" --if-generation-match="$1" >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# Lock body
# ---------------------------------------------------------------------------

# Render the lock body into the file named by $1.
_lock_body() {
  cat >"$1" <<EOF
holder=${LOCK_HOLDER}
origin=${LOCK_ORIGIN}
acquired_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
}

# Read one key=value field out of a lock body passed on stdin.
_lock_field() {
  awk -F= -v key="$1" '$1 == key { sub(/^[^=]*=/, ""); print; exit }'
}

# Age of a lock body in seconds, printed on stdout. Prints nothing when the
# body carries no parsable timestamp.
_lock_age_seconds() {
  local body="$1" acquired_at acquired_epoch
  acquired_at="$(_lock_field acquired_at <<<"${body}")"
  [[ -n "${acquired_at}" ]] || return 0
  acquired_epoch="$(date -u -d "${acquired_at}" +%s 2>/dev/null)" || return 0
  printf '%s\n' "$(( $(date -u +%s) - acquired_epoch ))"
}

# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

# Block until the lock is held by this run, stealing it if the current holder
# has exceeded the TTL. Dies once LOCK_TIMEOUT_SECONDS has elapsed.
lock_acquire() {
  if dry_run; then
    dry_note "acquire ${LOCK_URI} (holder ${LOCK_HOLDER}, waiting up to ${LOCK_TIMEOUT_SECONDS}s)"
    return 0
  fi

  local body_file deadline generation body age holder origin status
  body_file="$(mktemp)"
  # shellcheck disable=SC2064  # body_file is expanded now, on purpose.
  trap "rm -f '${body_file}'" RETURN
  deadline=$(( $(date -u +%s) + LOCK_TIMEOUT_SECONDS ))
  status="unknown"

  while true; do
    _lock_body "${body_file}"
    if _lock_put_if_absent "${body_file}"; then
      ok "Lock acquired: ${LOCK_URI} (holder ${LOCK_HOLDER})"
      return 0
    fi

    # The generation is read before the body, so that a lock replaced between
    # the two reads leaves us holding a stale generation. The conditional
    # delete below then refuses, which is the safe way to lose the race; the
    # other order would let an old body's timestamp condemn a fresh lock.
    if generation="$(_lock_generation)" && [[ -n "${generation}" ]] \
       && body="$(_lock_get)"; then
      holder="$(_lock_field holder <<<"${body}")"
      origin="$(_lock_field origin <<<"${body}")"
      age="$(_lock_age_seconds "${body}")"

      if [[ -z "${age}" ]]; then
        # A body we cannot parse came from a broken writer, and there is no way
        # to tell how old it is. Leaving the environment wedged forever is
        # worse than stealing from a run that may still be alive.
        warn "STEALING an unparsable lock at ${LOCK_URI}:"
        printf '%s\n' "${body}" >&2
        _lock_delete "${generation}" || log "Another run stole it first; retrying"
        status="stolen"
      elif (( age > LOCK_TTL_SECONDS )); then
        warn "STEALING a lock held for ${age}s, past the ${LOCK_TTL_SECONDS}s TTL."
        warn "  held by ${holder} from ${origin}"
        warn "  if that run is still alive, both runs will now fight over the environment"
        _lock_delete "${generation}" || log "Another run stole it first; retrying"
        status="stolen"
      else
        log "Waiting for the integration environment (held ${age}s by ${holder} from ${origin})"
        status="held by ${holder} from ${origin}"
      fi
    else
      # Either the holder released it between our write attempt and our read,
      # or GCS is not answering. Both are worth one more attempt.
      status="could not be created or read; check credentials and ${LOCK_URI}"
    fi

    (( $(date -u +%s) < deadline )) \
      || die "Timed out after ${LOCK_TIMEOUT_SECONDS}s waiting for ${LOCK_URI}: ${status}"

    # A lock we just stole or that vanished is retried straight away; only a
    # live holder is worth sleeping on.
    case "${status}" in
      "held by "*) sleep "${LOCK_POLL_SECONDS}" ;;
      *) sleep 1 ;;
    esac
  done
}

# Release the lock if this run still holds it. Safe to call when the lock was
# never acquired, which is why it can be wired to a trap before lock_acquire.
lock_release() {
  if dry_run; then
    dry_note "release ${LOCK_URI}"
    return 0
  fi

  local generation body holder
  generation="$(_lock_generation)" || generation=""
  if [[ -z "${generation}" ]]; then
    log "Lock already released"
    return 0
  fi
  body="$(_lock_get)" || { log "Lock already released"; return 0; }

  holder="$(_lock_field holder <<<"${body}")"
  if [[ "${holder}" != "${LOCK_HOLDER}" ]]; then
    # Our lock was stolen after the TTL and the object now belongs to another
    # run. Deleting it would hand the environment to a third run while two are
    # already using it.
    warn "Not releasing ${LOCK_URI}: it is now held by ${holder}, not ${LOCK_HOLDER}"
    return 0
  fi

  if _lock_delete "${generation}"; then
    ok "Lock released"
  else
    # Only reachable if the lock was replaced between the read and the delete,
    # which means it is no longer ours to free.
    warn "Could not release ${LOCK_URI}: it changed underneath us"
  fi
}
