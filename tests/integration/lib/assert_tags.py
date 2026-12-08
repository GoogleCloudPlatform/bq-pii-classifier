#!/usr/bin/env python3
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
"""Assert what bq-pii-classifier actually wrote onto the fixture tables.

Two modes:

  (default)      every fixture column carries exactly the policy tag named in
                 expectations.json, and every fixture table exactly the
                 expected resource labels.
  --clean-slate  no fixture column carries any policy tag and no fixture table
                 carries any PII label. Run straight after seeding, this is
                 what makes a later pass attributable to this run rather than
                 inherited from whatever ran in the shared environment before.

Both modes read the live BigQuery schema rather than the solution's own
v_tagging_actions view: the point is to verify what landed on the tables, not
what the solution logged that it intended to do.

Configuration comes from the environment (PROJECT_ID, TEST_DATASET,
SOLUTION_DATASET, DATA_REGION), so it matches the shell side of the harness.

Exits 0 when every assertion holds, 1 otherwise.
"""

import argparse
import json
import os
import subprocess
import sys

GREEN = "\033[32m"
RED = "\033[31m"
DIM = "\033[2m"
BOLD = "\033[1m"
RESET = "\033[0m"

# Resource labels the solution applies are all prefixed this way, so a fixture
# table can be checked for "no PII labels" without knowing the taxonomy.
PII_LABEL_PREFIX = "contains_"


def sh(cmd):
    """Run a command and return stdout, raising with stderr attached on failure."""
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        raise RuntimeError(f"{' '.join(cmd)} failed:\n{proc.stderr.strip()}")
    return proc.stdout


def bq_query_json(project, location, sql):
    """Run a query and parse its JSON result rows."""
    out = sh(
        [
            "bq",
            f"--project_id={project}",
            f"--location={location}",
            "query",
            "--nouse_legacy_sql",
            "--format=json",
            "--quiet",
            sql,
        ]
    )
    return json.loads(out or "[]")


def bq_show(project, dataset, table):
    """Return the live table metadata, including schema and resource labels."""
    out = sh(
        [
            "bq",
            f"--project_id={project}",
            "show",
            "--format=prettyjson",
            f"{project}:{dataset}.{table}",
        ]
    )
    return json.loads(out)


def policy_tag_to_info_type(project, dataset, location):
    """Map every policy tag resource name the solution created to its info type."""
    rows = bq_query_json(
        project,
        location,
        f"SELECT policy_tag, info_type FROM `{project}.{dataset}.v_config_infotypes_policytags_map`",
    )
    return {r["policy_tag"]: r["info_type"] for r in rows}


def column_info_types(schema_fields, tag_map):
    """Resolve each top-level column to the info type of its attached policy tag."""
    result = {}
    for field in schema_fields:
        names = (field.get("policyTags") or {}).get("names") or []
        if not names:
            result[field["name"]] = None
        else:
            # An unknown tag means something outside the solution tagged the
            # column; surface the raw id rather than silently reporting None.
            result[field["name"]] = tag_map.get(names[0], f"UNKNOWN({names[0]})")
    return result


def tagged_columns(schema_fields):
    """Names of the top-level columns that carry any policy tag at all."""
    return [
        field["name"]
        for field in schema_fields
        if (field.get("policyTags") or {}).get("names")
    ]


def pii_labels(metadata):
    """The solution-applied resource labels present on a table."""
    labels = metadata.get("labels") or {}
    return {k: v for k, v in labels.items() if k.startswith(PII_LABEL_PREFIX)}


def report(failures, passed_message):
    """Print the verdict and return the process exit code."""
    print()
    if failures:
        print(f"{RED}{BOLD}{len(failures)} assertion(s) failed{RESET}")
        for failure in failures:
            print(f"  - {failure}")
        return 1
    print(f"{GREEN}{BOLD}{passed_message}{RESET}")
    return 0


def assert_clean_slate(project, test_dataset, expectations):
    """Assert the freshly seeded fixtures carry no tags and no PII labels.

    fixtures/seed.sh re-creates every table with CREATE OR REPLACE TABLE, which
    is supposed to drop the policy tags and resource labels a previous run left
    behind. That is the assumption the whole shared-environment design rests
    on, so it is checked here rather than trusted.
    """
    failures = []

    print(f"{BOLD}Fixture reset{RESET}")
    for table in expectations["columns"]:
        metadata = bq_show(project, test_dataset, table)

        tagged = tagged_columns(metadata["schema"]["fields"])
        if tagged:
            failures.append(
                f"{table}: still tagged after re-creation: {', '.join(tagged)}"
            )
            print(f"  {RED}FAIL{RESET} {table} still carries policy tags on {tagged}")
        else:
            print(f"  {GREEN}pass{RESET} {table} has no policy tags")

        stale_labels = pii_labels(metadata)
        if stale_labels:
            failures.append(
                f"{table}: still labeled after re-creation: {stale_labels}"
            )
            print(f"  {RED}FAIL{RESET} {table} still carries PII labels {stale_labels}")
        else:
            print(f"  {GREEN}pass{RESET} {table} has no PII labels")

    return report(
        failures,
        "Fixtures reset to a clean slate; anything tagged from here is this run's work",
    )


def assert_expectations(
    project, test_dataset, solution_dataset, location, expectations
):
    """Assert the tags and labels on the fixtures match expectations.json."""
    tag_map = policy_tag_to_info_type(project, solution_dataset, location)
    print(
        f"{DIM}Resolved {len(tag_map)} policy tags from the solution config view{RESET}\n"
    )

    failures = []

    print(f"{BOLD}Column policy tags{RESET}")
    for table, expected_columns in expectations["columns"].items():
        metadata = bq_show(project, test_dataset, table)
        actual = column_info_types(metadata["schema"]["fields"], tag_map)

        for column, expected in expected_columns.items():
            got = actual.get(column, "<column missing>")
            if got == expected:
                print(
                    f"  {GREEN}pass{RESET} {table}.{column} -> {expected or 'no tag'}"
                )
            else:
                failures.append(
                    f"{table}.{column}: expected {expected or 'no tag'}, got {got or 'no tag'}"
                )
                print(
                    f"  {RED}FAIL{RESET} {table}.{column} -> expected "
                    f"{expected or 'no tag'}, got {got or 'no tag'}"
                )

        # A column the expectations do not know about means the fixtures
        # drifted, and an untracked column could be silently going untested.
        for column in actual:
            if column not in expected_columns:
                failures.append(f"{table}.{column}: unexpected column in fixture table")
                print(
                    f"  {RED}FAIL{RESET} {table}.{column} -> not covered by expectations.json"
                )

    print(f"\n{BOLD}Table resource labels{RESET}")
    for table, expected_labels in expectations["labels"].items():
        metadata = bq_show(project, test_dataset, table)
        actual_labels = metadata.get("labels") or {}

        for key, value in expected_labels.items():
            if actual_labels.get(key) == value:
                print(f"  {GREEN}pass{RESET} {table} has {key}={value}")
            else:
                failures.append(
                    f"{table}: expected label {key}={value}, got {actual_labels.get(key)!r}"
                )
                print(
                    f"  {RED}FAIL{RESET} {table} missing {key}={value} "
                    f"(got {actual_labels.get(key)!r})"
                )

        if not expected_labels:
            unexpected = pii_labels(metadata)
            if unexpected:
                failures.append(f"{table}: expected no PII labels, got {unexpected}")
                print(
                    f"  {RED}FAIL{RESET} {table} should carry no PII labels, got {unexpected}"
                )
            else:
                print(f"  {GREEN}pass{RESET} {table} carries no PII labels")

    return report(failures, "All tag and label assertions passed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--clean-slate",
        action="store_true",
        help="assert the fixtures carry no tags or PII labels yet",
    )
    args = parser.parse_args()

    here = os.path.dirname(os.path.abspath(__file__))
    with open(os.path.join(here, "..", "expectations.json")) as fh:
        expectations = json.load(fh)

    project = os.environ["PROJECT_ID"]
    test_dataset = os.environ["TEST_DATASET"]

    if args.clean_slate:
        return assert_clean_slate(project, test_dataset, expectations)

    return assert_expectations(
        project,
        test_dataset,
        os.environ["SOLUTION_DATASET"],
        os.environ["DATA_REGION"],
        expectations,
    )


if __name__ == "__main__":
    sys.exit(main())
