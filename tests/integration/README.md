# Live integration test

Deploys this commit of the solution into a real Google Cloud project, runs an inspection over a set
of synthetic PII tables, and asserts what it actually did to them.

Unit tests cover the Java services in isolation. This covers everything they cannot: the Terraform
modules, the Cloud Run wiring, the DLP templates, the Data Catalog taxonomy, and whether BigQuery
ends up enforcing the policy tags the solution applies.

## What it proves

1. An inspection run completes with every dispatched table accounted for.
2. The run reports no non-retryable errors and no failed dispatches.
3. **Every fixture column carries exactly the expected policy tag** — including the columns that
   must carry none. The `orders` table is a pure negative control; without it, a solution that
   tagged every column in sight would pass.
4. Table resource labels match.
5. **Column-level access control is enforced.** A service account with `bigquery.dataViewer` but no
   `datacatalog.categoryFineGrainedReader` must be refused `customers.email_address` and served
   `customers.customer_id`. A tag nothing enforces is worthless, and this is the only stage that
   catches that. The refusal has to name a policy tag, because a reader that simply lacked read
   access would also be denied and would prove nothing.
6. **The checked-in BigQuery schemas still match the live tables.** See
   [schema drift](#schema-drift) below.
7. **A second `terraform apply` does not destroy the accumulated DLP findings.** See
   [the second apply](#the-second-apply) below.

Expected results live in [`expectations.json`](expectations.json). Changing the fixtures means
changing that file: an unexpected column fails the run rather than going quietly untested.

## Running it

```bash
PROJECT_ID=<your project> tests/integration/bootstrap.sh   # once per project
PROJECT_ID=<your project> tests/integration/run.sh
```

A full run takes roughly half an hour, of which the last few minutes are the second
`terraform apply` described below. `SKIP_REAPPLY_CHECK=true` drops that stage while iterating
locally; the schema drift check before it is seconds and always runs.

To see exactly what a run would do to a project without touching it:

```bash
PROJECT_ID=<your project> tests/integration/run.sh --dry-run
```

Prerequisites: `gcloud` and `bq`, `python3`, `curl`, and Terraform >= 1.12.1 (required by
`terraform/terraform.tf`). No local Docker, JDK or Maven — images are built by Cloud Build.
Authentication is whatever `gcloud` is already using, so `gcloud auth login` plus
`gcloud auth application-default login` is enough; no specific account is assumed.

`bootstrap.sh` needs the project to exist with billing linked, and does the rest: enables the APIs,
creates the Terraform, Cloud Build and test-reader service accounts, grants you the right to
impersonate the Terraform one, and creates the state bucket and Artifact Registry repository. It is
idempotent, so re-run it after changing a role list.

**Every operator who runs the harness locally has to run `bootstrap.sh` themselves, once.** It
grants `roles/iam.serviceAccountTokenCreator` *to the caller*, and a project bootstrapped by
somebody else — or by CI — has granted it to them and not to you. Without it `terraform apply`
fails on the impersonation in `terraform/main.tf`, and the access-control stage fails to mint a
token for the test reader. When re-running it against a project that CI also uses, pass
`CI_SERVICE_ACCOUNT` so the CI grants are re-asserted rather than left behind:

```bash
PROJECT_ID=<project> \
COMPUTE_REGION=<region> \
CI_SERVICE_ACCOUNT=<ci sa email> \
  tests/integration/bootstrap.sh
```

`COMPUTE_REGION` matters from the very first run: the default is `us-central1`, and a project
bootstrapped in another region has its Artifact Registry repository and state bucket there. Set it
to the same value you bootstrapped with. `run.sh` checks this before it does anything expensive and
names the region in the error, so a mismatch costs two seconds rather than a confusing failure
eight minutes into a Cloud Build.

### Configuration

| Variable           | Default                          | What it is                                        |
| ------------------ | -------------------------------- | ------------------------------------------------- |
| `PROJECT_ID`       | *required*                       | project the solution is deployed into             |
| `COMPUTE_REGION`   | `us-central1`                    | Cloud Run, Scheduler, Artifact Registry            |
| `DATA_REGION`      | `$COMPUTE_REGION`                | BigQuery datasets and the taxonomy                 |
| `TEST_DATASET`     | `bqpii_integration_fixtures`     | dataset holding the fixtures                       |
| `SOLUTION_DATASET` | `bq_pii_classifier`              | dataset the solution creates for itself            |
| `IMAGE_TAG`        | short git SHA                    | tag the service images are built and deployed with |
| `TF_SA`            | `bq-pii-classifier-terraform`    | service account Terraform impersonates             |
| `OPERATOR_ACCOUNT` | active `gcloud` account          | identity the run is attributed to                  |
| `CI_SERVICE_ACCOUNT` | unset                          | `bootstrap.sh` only: also grant this CI identity   |
| `SKIP_REAPPLY_CHECK` | `false`                        | `true` drops the second apply in stage 9           |

`LOCK_TIMEOUT_SECONDS`, `LOCK_TTL_SECONDS` and `POLL_TIMEOUT_SECONDS` are the other knobs worth
knowing about; see [`lib/lock.sh`](lib/lock.sh) and [`run.sh`](run.sh).

## Layout

```
run.sh                  single entrypoint, runs the whole loop
bootstrap.sh            one-time setup of a dev or integration project
lib/common.sh           environment-driven config and shared helpers
lib/lock.sh             GCS advisory lock
lib/lock_test.sh        offline unit test for the lock, needs no credentials
lib/assert_tags.py      tag, label and clean-slate assertions
lib/assert_schemas.py   checked-in BigQuery schemas against the live tables
fixtures/seed.sh        create or reset the synthetic PII tables
expectations.json       ground truth
integration.tfvars.tpl  Terraform variables template
```

## What CI does

`.github/workflows/integration-test.yml` runs exactly the same `run.sh` against a shared project.

It triggers on `pull_request`, and on `workflow_dispatch` for manual runs.

**`pull_request`, deliberately not `pull_request_target`.** The latter runs in the base
repository's context and so can hand secrets to a workflow that checks out a contributor's code.
That makes it a fundamentally insecure trigger, and Google's organization-level scanning rejects
it outright. Under `pull_request` a fork's code simply never receives a secret, which removes the
hazard rather than managing it.

**The `run-integration-test` label is a cost control, not a security boundary.** Since a fork gets
no credentials either way, the label's only job is to stop a ten-minute deploy running on every
push to every pull request. A maintainer adds it to the ones worth the time and the cloud spend,
and removes it to stop further runs. It stays on across pushes, so each new commit on a labelled
pull request re-tests automatically.

**A fork's pull request cannot run it, and is skipped rather than failed.** The workflow detects
`github.event.pull_request.head.repo.fork`, reports in the job summary that a fork has no access
to secrets, and points at the manual path. To test a fork's changes, a maintainer runs the
workflow from the Actions tab with `ref` set to `refs/pull/<number>/merge`, which executes from
the base repository where the credentials live. The same input accepts any branch, tag or SHA.

On `pull_request` the workflow tests the **merge commit** — the code as it would land, not the
branch tip in isolation. That is also the SHA the images are tagged with.

There is no pull request comment. The check's own pass or fail status is the signal, which keeps
the job down to `contents: read` and `id-token: write` and avoids needing a writable token.

Authentication is Workload Identity Federation, never a service account key. The repository needs
these four values, each readable as either an Actions variable or a secret. The workflow resolves
`vars.X || secrets.X` so that runs started by Dependabot, which read a separate store, work too:

| Name                          | Value                                      |
| ----------------------------- | ------------------------------------------ |
| `INTEGRATION_WIF_PROVIDER`    | full provider resource name                 |
| `INTEGRATION_SERVICE_ACCOUNT` | CI service account email                    |
| `INTEGRATION_PROJECT_ID`      | the shared integration project              |
| `INTEGRATION_REGION`          | its region, used for both compute and data  |

Set the pool, provider and service account up as `google-github-actions/auth` documents, then grant
that account what it needs:

```bash
PROJECT_ID=<integration project> \
CI_SERVICE_ACCOUNT=<ci sa email> \
  tests/integration/bootstrap.sh
```

Runs queue rather than overlap (`concurrency: integration-test` with `cancel-in-progress: false`).
Canceling mid `terraform apply` would leave the shared environment half applied, which is worse
than waiting.

## The lock

One run at a time owns the environment. The lock is a GCS object in the Terraform state bucket,
`gs://${PROJECT_ID}-bq-pii-classifier/locks/integration.lock`, rather than a GitHub concurrency
group, because it also has to serialize a developer's local run against a CI run — a concurrency
group only knows about CI.

Acquiring blocks for up to 40 minutes, polling every 20 seconds and printing who holds the lock and
since when, so a waiting developer can see what they are waiting for. A lock older than 60 minutes
is stolen with a loud warning: a canceled CI job never runs its cleanup, and without a TTL that
would wedge the environment until somebody deleted the object by hand. Release runs from an `EXIT`
trap, so a failed run still frees it, and only ever deletes a lock this run still holds.

Both the steal and the release delete the object conditionally on the generation they read, so two
runs racing to steal the same expired lock cannot both come away holding it — the loser's delete is
refused and it goes back to waiting.

The contention, expiry and stolen-lock paths are the ones a happy-path run never reaches, so they
have their own offline test:

```bash
tests/integration/lib/lock_test.sh   # no credentials, no network, ~4 seconds
```

## Why the fixtures are reset every run

`fixtures/seed.sh` re-creates all four tables with `CREATE OR REPLACE TABLE` before every run. This
is the reason the test means anything in a shared environment: the replacement drops the policy tags
and resource labels the previous run's deployment applied, so a pass proves *this* run applied them
rather than inheriting them from whatever ran last.

That reset is load-bearing, so it is checked rather than assumed. Right after seeding,
`lib/assert_tags.py --clean-slate` re-reads every table and fails the run if any policy tag or
`contains_*` label survived.

## Schema drift

Two tables in the solution's dataset are written by a Google service rather than by Terraform, and
both grow columns on their own:

| Table | Who adds fields | Whose job it is to keep the JSON current |
| ----- | --------------- | ---------------------------------------- |
| `standard_dlp_results` | DLP, as it learns to describe new kinds of content | regenerate the file from a live table |
| `run_googleapis_com_stdout` | the Cloud Logging sink, when a service emits a new `jsonPayload` field | **whoever adds the logging field, in the same change** |

Terraform owns both schemas. A field the live table has and the checked-in JSON does not is a
column the next apply plans to drop, and dropping a BigQuery column is a `ForceNew` change: the
table is destroyed and recreated and its data is gone. `terraform_data_deletion_protection` now
defaults to `true`, so that becomes a failed apply rather than silent data loss — but a
`deletion_protection` error does not tell an operator what to do about it.

Stage 8 does. It diffs both live schemas against the files and names the fields that are missing:

```
  FAIL schema drift: bq_pii_classifier.standard_dlp_results has 2 field(s) not in
       terraform/modules/bigquery/schema/standard_dlp_results.json:
         + location.content_locations.audio_location
         + location.content_locations.audio_location.duration
       Add them to the schema file; terraform will otherwise try to drop them
       and the apply will fail on deletion_protection.
```

Records are listed alongside their children, because Terraform drops the whole subtree and naming
only the leaves would under-report what is about to be lost. It runs before stage 9 so this
message arrives instead of the apply's.

To adopt what DLP has added:

```bash
bq --project_id=<project> show --schema --format=prettyjson \
  <project>:<dataset>.standard_dlp_results
```

Reformat to match the file — two-space indent, keys sorted, trailing newline — and check the diff
is additions only.

## Deletion protection

`integration.tfvars.tpl` sets `terraform_data_deletion_protection = true`, deliberately matching
what a real deployment runs rather than the unprotected setting a disposable test project could
get away with. Protection is the thing standing between a schema diff and lost inspection history,
so the harness exercises it rather than testing around it.

Nothing here runs `terraform destroy`, so this costs the harness nothing. A teardown would need
`-var terraform_data_deletion_protection=false`.

## The second apply

The last stage applies the same Terraform a second time and then asserts that
`standard_dlp_results` — the table the DLP findings land in — still has the `creationTime` it had
before, and has not lost rows.

The stage exists because a second apply used to do the opposite, destroying and recreating the
table over the columns DLP had added to it. Stage 8 and deletion protection should both now catch
that first, and this stage is the backstop that proves no replacement actually happened.
`creationTime` is the assertion that matters: a recreated table gets a new one, whatever the row
count happens to say. The row count is checked too, and the stage says so explicitly when the
table is empty, because then that half of the check proves nothing.

**The second apply is not a no-op even when everything is correct.** `random_id.run_id` in
`modules/bq-remote-function` uses `keepers = { timestamp = timestamp() }`, so it changes on every
apply and cascades into the source zip and the BigQuery deploy job. Three or four resources are
replaced every time, correctly. Nothing here asserts an empty plan; it asserts about one table.

That churn is what costs the few minutes, so the stage can be skipped:

```bash
SKIP_REAPPLY_CHECK=true PROJECT_ID=<your project> tests/integration/run.sh
```

It defaults to running. A regression test nobody runs is not one.

## Why there is no teardown

The run deliberately does not `terraform destroy`. The environment is shared and long lived, and the
next run re-converges it with its own `terraform apply`. Destroying it would mean every run paid for
a full rebuild of the taxonomy, the Cloud Run services and the log sink, and a run canceled between
destroy and apply would leave nothing behind for the next one.

## Cost

Cents per run. The fixtures are 200 rows per table, the scan scope is one dataset, and Cloud Run
scales to zero. Keep it that way: pointing `datasets_include_list` at anything real is how this gets
expensive.

## Unwedging the environment

**A lock nobody holds.** Wait for the 60 minute TTL, or delete it:

```bash
gcloud storage rm gs://${PROJECT_ID}-bq-pii-classifier/locks/integration.lock
```

Read it first — `gcloud storage cat` on the same path prints the holder and where it came from.

**A half-applied deployment**, usually from a canceled run: just run the harness again. The apply is
convergent and the fixture reset makes the following assertions honest regardless of what the
previous attempt left behind.

**A stuck `terraform apply`,** complaining it cannot update a Cloud Scheduler job: the harness leaves
both schedulers paused and Terraform cannot update a paused job. `run.sh` resumes them before
applying, so re-running it clears this on its own.

**A run that hangs waiting for the Tagger.** Check Cloud Logging rather than the solution's
`v_run_summary_counts` view. For roughly ten minutes after a fresh apply, the log sink feeding those
views silently drops entries — its writer identity has not yet picked up the dataset grant Terraform
creates alongside it — so the views can show a run that never completes while every table was in
fact tagged correctly. That is why the harness gates on Cloud Logging, and why it reports the sink
gap as a warning instead of failing on it.

Measured on the first live run of this harness, against a project deploying the solution for the
first time: the inspection fired about a minute after `terraform apply` finished, Cloud Logging
recorded 87 entries for the run, and the sink exported 17 of them. The run itself completed and
every assertion passed, because nothing in the harness depends on those views.

## Fixtures

| Table       | Covers                                                                           |
| ----------- | -------------------------------------------------------------------------------- |
| `customers` | `EMAIL_ADDRESS`, `PHONE_NUMBER`, `CUSTOM_PAYMENT_METHOD` (dictionary), plus untagged columns |
| `employees` | `CUSTOM_EMPLOYEE_ID` (custom regex)                                              |
| `freetext`  | two info types in one column, which must resolve to `MIXED`                      |
| `orders`    | negative control, nothing may be tagged                                          |

`terraform/example-standard-mode.tfvars` ships a `CUSTOM_EMAIL` regex that overlaps the standard
`EMAIL_ADDRESS` detector. Two info types on one column resolve to `MIXED`, which would make the
email assertion non-deterministic, so `integration.tfvars.tpl` uses a non-overlapping employee-id
pattern instead. Do not copy the example's regex in here.
