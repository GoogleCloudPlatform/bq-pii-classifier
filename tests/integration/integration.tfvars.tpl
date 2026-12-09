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

# Terraform variables for the integration environment.
#
# Rendered by tests/integration/run.sh into a file outside the repository, so
# the resolved project id and operator identity never land in a commit. Edit
# this template, never the rendered output.

project             = "__PROJECT_ID__"
compute_region      = "__COMPUTE_REGION__"
data_region         = "__DATA_REGION__"
source_data_regions = ["__DATA_REGION__"]

bigquery_dataset_name = "__SOLUTION_DATASET__"

# Scan scope: only the fixture dataset, so a run costs cents and finishes fast.
# Pointing this at anything real is how an integration run gets expensive.
projects_include_list = []
datasets_include_list = ["__PROJECT_ID__.__TEST_DATASET__"]
datasets_exclude_list = []
tables_exclude_list   = []

# Required for the column-level access-control assertion: without it the
# taxonomy is created but BigQuery does not enforce it, and the test would be
# checking that tags exist rather than that they do anything.
data_catalog_taxonomy_activated_policy_types = ["FINE_GRAINED_ACCESS_CONTROL"]

custom_info_types_dictionaries = [
  {
    name       = "CUSTOM_PAYMENT_METHOD"
    likelihood = "LIKELY"
    dictionary = ["Debit Card", "Credit Card"]
  }
]

# NOTE: terraform/example-standard-mode.tfvars ships a CUSTOM_EMAIL regex that
# overlaps the standard EMAIL_ADDRESS detector. Two info types on one column
# resolve to MIXED, which would make the email assertion non-deterministic. An
# employee-id pattern exercises the same custom-regex code path with no
# overlap, so do not copy the example's regex in here.
custom_info_types_regex = [
  {
    name       = "CUSTOM_EMPLOYEE_ID"
    likelihood = "LIKELY"
    regex      = "EMP-[0-9]{6}"
  }
]

classification_taxonomy = [
  {
    info_type          = "EMAIL_ADDRESS"
    info_type_category = "Standard"
    policy_tag         = "email"
    classification     = "P1"
    labels             = [{ key = "contains_email_pii", value = "true" }]
  },
  {
    info_type          = "PHONE_NUMBER"
    info_type_category = "Standard"
    policy_tag         = "phone"
    classification     = "P2"
    labels             = [{ key = "contains_phone_pii", value = "true" }]
  },
  {
    info_type          = "CUSTOM_PAYMENT_METHOD"
    info_type_category = "Custom Dictionary"
    policy_tag         = "payment_method"
    classification     = "P1"
    labels             = [{ key = "contains_payment_pii", value = "true" }]
  },
  {
    info_type          = "CUSTOM_EMPLOYEE_ID"
    info_type_category = "Custom Regex"
    policy_tag         = "employee_id"
    classification     = "P2"
    labels             = [{ key = "contains_employee_pii", value = "true" }]
  },
  {
    # Special placeholder, must not be removed.
    info_type          = "MIXED"
    info_type_category = "Custom"
    policy_tag         = "mixed_pii"
    classification     = "P1"
    labels             = [{ key = "contains_mixed_pii", value = "true" }]
  },
]

domain_mapping = [
  {
    project  = "__PROJECT_ID__"
    domain   = "integration"
    datasets = []
  }
]

# The principal running the harness: a developer locally, the federated CI
# service account in GitHub Actions. It is the only identity granted
# fine-grained reader access, which is what leaves the test reader service
# account unable to read the tagged columns.
iam_mapping = {
  integration = {
    P1 = ["__OPERATOR_PRINCIPAL__"]
    P2 = ["__OPERATOR_PRINCIPAL__"]
  }
}

# Actually apply tags and labels; a dry run would make the test meaningless.
is_dry_run_tags   = "False"
is_dry_run_labels = "False"

terraform_service_account = "__TF_SA__"

is_auto_dlp_mode = false

tagging_dispatcher_service_image    = "bqsc-tagging-dispatcher-service:__IMAGE_TAG__"
inspection_dispatcher_service_image = "bqsc-inspection-dispatcher-service:__IMAGE_TAG__"
inspector_service_image             = "bqsc-inspector-service:__IMAGE_TAG__"
tagger_service_image                = "bqsc-tagger-service:__IMAGE_TAG__"

# Both schedulers are paused right after apply; run.sh triggers the inspection
# one on demand. The expressions only need to be valid, never to fire.
inspection_cron_expression = "0 0 * * *"
tagging_cron_expression    = "0 12 1 * *"

# Fixtures are 200 rows, so this scans all of them.
table_scan_limits_json_config = {
  limitType = "NUMBER_OF_ROWS"
  limits = {
    "10000" = "200"
  }
}

# false => a column with several detected info types reports MIXED, which is
# what the freetext.notes assertion expects.
promote_mixed_info_types = false

# Deliberately the same value a real deployment runs with, rather than the
# unprotected setting a test environment could get away with. The point of this
# harness is to exercise the configuration users actually have, and deletion
# protection is load-bearing: it is what turns an apply that would drop a column
# from the DLP results table into a failure instead of silent data loss.
#
# Nothing here runs `terraform destroy`, so this costs the harness nothing. A
# teardown would need `-var terraform_data_deletion_protection=false`.
terraform_data_deletion_protection = true
