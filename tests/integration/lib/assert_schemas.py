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
"""Assert the checked-in BigQuery schemas still match the live tables.

Two tables in the solution's dataset are written by a Google service rather
than by Terraform, and both grow columns on their own:

  standard_dlp_results      DLP adds nested fields under
                            location.content_locations as it learns to describe
                            new kinds of content. The field set is Google's to
                            decide.
  run_googleapis_com_stdout the Cloud Logging sink adds a column whenever a
                            service emits a jsonPayload field it has not seen.
                            Those fields are defined in this repository, so
                            keeping this one in sync is on whoever adds one.

Terraform owns both schemas, so a field the live table has and the checked-in
JSON does not is a column Terraform will plan to drop. Dropping a BigQuery
column is a ForceNew change: with deletion_protection on the apply fails, and
with it off the table is destroyed and recreated and its data is gone.

Either way the operator needs to add the field to the JSON, and neither failure
says so. This check runs before the re-apply stage and says it directly.

Configuration comes from the environment (PROJECT_ID, SOLUTION_DATASET, and
optionally DLP_RESULTS_TABLE), matching the shell side of the harness.

Exits 0 when both schemas are in sync, 1 otherwise.
"""

import json
import os
import subprocess
import sys

GREEN = "\033[32m"
RED = "\033[31m"
DIM = "\033[2m"
BOLD = "\033[1m"
RESET = "\033[0m"

REPO_DIR = os.path.abspath(
    os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..")
)
SCHEMA_DIR = os.path.join("terraform", "modules", "bigquery", "schema")


def sh(cmd):
    """Run a command and return stdout, raising with stderr attached on failure."""
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        raise RuntimeError(f"{' '.join(cmd)} failed:\n{proc.stderr.strip()}")
    return proc.stdout


def live_schema(project, dataset, table):
    """Return the live table's schema fields."""
    out = sh(
        [
            "bq",
            f"--project_id={project}",
            "show",
            "--schema",
            "--format=prettyjson",
            f"{project}:{dataset}.{table}",
        ]
    )
    return json.loads(out)


def flatten(fields, prefix=""):
    """Flatten a BigQuery schema to dotted paths, records included.

    Records are listed alongside their children because Terraform drops the
    whole subtree when a record is missing, and naming only the leaves would
    under-report what is about to be lost.
    """
    paths = []
    for field in fields:
        path = prefix + field["name"]
        paths.append(path)
        if field.get("fields"):
            paths.extend(flatten(field["fields"], path + "."))
    return paths


def check_table(project, dataset, table, schema_file):
    """Compare one live table against its checked-in schema.

    Returns a failure string, or None when the two are in sync.
    """
    relative = os.path.join(SCHEMA_DIR, schema_file)
    with open(os.path.join(REPO_DIR, relative)) as fh:
        declared = flatten(json.load(fh))
    live = flatten(live_schema(project, dataset, table))

    missing = [path for path in live if path not in set(declared)]
    # The opposite direction is not a hazard: Terraform simply adds a declared
    # column the table does not have yet. Still worth printing, because it is
    # usually a typo rather than an intention.
    undeployed = [path for path in declared if path not in set(live)]

    print(
        f"  {DIM}{dataset}.{table}: {len(live)} live, {len(declared)} declared{RESET}"
    )

    if undeployed:
        print(
            f"  {DIM}  declared but not on the live table: "
            f"{', '.join(undeployed)}{RESET}"
        )

    if not missing:
        print(f"  {GREEN}pass{RESET} {dataset}.{table} matches {schema_file}")
        return None

    print(
        f"  {RED}FAIL{RESET} schema drift: {dataset}.{table} has {len(missing)} "
        f"field(s) not in\n       {relative}:"
    )
    for path in missing:
        print(f"         {RED}+{RESET} {path}")
    print(
        "       Add them to the schema file; terraform will otherwise try to drop them"
        "\n       and the apply will fail on deletion_protection."
    )
    return f"{dataset}.{table}: {len(missing)} field(s) missing from {schema_file}: {', '.join(missing)}"


def main():
    project = os.environ["PROJECT_ID"]
    dataset = os.environ["SOLUTION_DATASET"]
    dlp_table = os.environ.get("DLP_RESULTS_TABLE", "standard_dlp_results")

    tables = [
        (dlp_table, "standard_dlp_results.json"),
        ("run_googleapis_com_stdout", "run_googleapis_com_stdout.json"),
    ]

    print(f"{BOLD}Checked-in schemas against the live tables{RESET}")
    failures = [
        failure
        for failure in (
            check_table(project, dataset, table, schema_file)
            for table, schema_file in tables
        )
        if failure
    ]

    print()
    if failures:
        print(f"{RED}{BOLD}{len(failures)} schema(s) have drifted{RESET}")
        for failure in failures:
            print(f"  - {failure}")
        return 1
    print(f"{GREEN}{BOLD}Both checked-in schemas match their live tables{RESET}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
