# https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/bigquery_table
# https://registry.terraform.io/providers/hashicorp/google/latest/docs/resources/bigquery_dataset


######## Datasets ##############################################################

resource "google_bigquery_dataset" "results_dataset" {
  project = var.project
  location = var.region
  dataset_id = var.dataset
  description = "To store DLP results from BQ PII Classifier solution"
  # contents have deletion_protection set according to user configuration
  delete_contents_on_destroy = true
  labels = var.default_labels
}

# Logging BQ sink must be able to write data to logging table in the dataset
resource "google_bigquery_dataset_iam_member" "logging_sink_access" {
  dataset_id = google_bigquery_dataset.results_dataset.dataset_id
  role = "roles/bigquery.dataEditor"
  member = var.logging_sink_sa
}

##### Tables #######################################################

resource "google_bigquery_table" "standard_dlp_results_table" {

  #count = var.is_auto_dlp_mode ? 0 : 1

  project = var.project
  dataset_id = google_bigquery_dataset.results_dataset.dataset_id
  table_id = var.standard_dlp_results_table_name

  # ingestion time partitioning
  time_partitioning {
    type = "DAY"
  }

  # use job_name as a cluster to limit the number of bytes scanned to lookup job results
  clustering = ["job_name"]

  # DLP writes its findings into this table itself, and extends the table as it
  # goes: nested fields appear under location.content_locations whenever the
  # service learns to describe another kind of content. The additions measured
  # so far are video_location with its duration and time_offset trees,
  # image_location.page_number, and metadata_location.key_value_metadata_label
  # with its key.
  #
  # Terraform still owns this schema, so the file below has to be kept current
  # with what DLP actually writes. When it is not, Terraform reads the service's
  # columns as drift and plans to drop them, and dropping a BigQuery column is a
  # ForceNew change that destroys and recreates the table. That is not survivable
  # here: the Tagger reads this table to choose policy tags, and every query in
  # docs/common-reporting.md is built on it.
  #
  # Two things keep that from turning into data loss. deletion_protection, which
  # now defaults to true, turns the drop into a failed apply rather than a silent
  # replacement. And stage 8 of tests/integration/run.sh diffs the live schema
  # against this file and names the missing fields, so the failure arrives as
  # something an operator can act on instead of a deletion_protection error.
  #
  # The field set here is Google's to decide, not ours. When DLP adds a modality,
  # regenerate this file from a live table:
  #
  #   bq show --schema --format=prettyjson <project>:<dataset>.standard_dlp_results
  #
  # and reformat it to match - two-space indent, keys sorted, trailing newline.
  schema = file("modules/bigquery/schema/standard_dlp_results.json")

  deletion_protection = var.terraform_data_deletion_protection
  labels = var.default_labels
}

resource "google_bigquery_table" "logging_table" {
  project = var.project
  dataset_id = google_bigquery_dataset.results_dataset.dataset_id
  # don't change the name so that cloud logging can find it
  table_id = "run_googleapis_com_stdout"

  # This table is written by the Cloud Logging sink, which adds a column every
  # time the services emit a jsonPayload field it has not seen before. It has
  # not drifted - a live deployment measured 82 fields against the 82 declared
  # - and that is not luck: unlike the DLP results table, whose field set is
  # Google's to decide, every field here comes from logging code in this
  # repository.
  #
  # So the rule is a rule about changing this repository: anyone adding a
  # structured-logging field to a service must add it to
  # schema/run_googleapis_com_stdout.json in the same change. Skip that and the
  # next apply plans to drop the column the sink added, which with
  # deletion_protection on fails the apply and with it off would destroy the
  # log history. The drift check in tests/integration/run.sh covers this table
  # too and will name the missing field.
  time_partitioning {
    type = "DAY"
    #expiration_ms = 604800000 # 7 days
  }

  schema = file("modules/bigquery/schema/run_googleapis_com_stdout.json")

  deletion_protection = var.terraform_data_deletion_protection
  labels = var.default_labels
}


### Monitoring Views ##################################################

resource "google_bigquery_table" "logging_view_tag_history" {
  dataset_id = google_bigquery_dataset.results_dataset.dataset_id
  table_id = "v_log_tag_history"

  deletion_protection = var.terraform_data_deletion_protection

  view {
    use_legacy_sql = false
    query = templatefile("modules/bigquery/views/v_log_tag_history.tpl",
    {
      project = var.project
      dataset = var.dataset
      logging_table = google_bigquery_table.logging_table.table_id
    }
    )
  }
  labels = var.default_labels
}

resource "google_bigquery_table" "logging_view_label_history" {
  dataset_id = google_bigquery_dataset.results_dataset.dataset_id
  table_id = "v_log_label_history"

  deletion_protection = var.terraform_data_deletion_protection

  view {
    use_legacy_sql = false
    query = templatefile("modules/bigquery/views/v_log_label_history.tpl",
      {
        project = var.project
        dataset = var.dataset
        logging_table = google_bigquery_table.logging_table.table_id
      }
    )
  }
  labels = var.default_labels
}

resource "google_bigquery_table" "logging_view_steps" {
  dataset_id = google_bigquery_dataset.results_dataset.dataset_id
  table_id = "v_steps"

  deletion_protection = var.terraform_data_deletion_protection

  view {
    use_legacy_sql = false
    query = templatefile("modules/bigquery/views/v_steps.tpl",
    {
      project = var.project
      dataset = var.dataset
      logging_table = google_bigquery_table.logging_table.table_id
    }
    )
  }
  labels = var.default_labels
}

resource "google_bigquery_table" "view_service_calls" {
  dataset_id = google_bigquery_dataset.results_dataset.dataset_id
  table_id = "v_service_calls"

  deletion_protection = var.terraform_data_deletion_protection

  view {
    use_legacy_sql = false
    query = templatefile("modules/bigquery/views/v_service_calls.tpl",
    {
      project = var.project
      dataset = var.dataset
      logging_view_steps = google_bigquery_table.logging_view_steps.table_id
    }
    )
  }
  labels = var.default_labels
}

resource "google_bigquery_table" "logging_view_broken_steps" {
  dataset_id = google_bigquery_dataset.results_dataset.dataset_id
  table_id = "v_broken_steps"

  deletion_protection = var.terraform_data_deletion_protection

  view {
    use_legacy_sql = false
    query = templatefile("modules/bigquery/views/v_broken_steps.tpl",
    {
      project = var.project
      dataset = var.dataset
      v_service_calls = google_bigquery_table.view_service_calls.table_id
      logging_table = google_bigquery_table.logging_table.table_id
      inspection_templates_count = var.inspection_templates_count
    }
    )
  }
  labels = var.default_labels
}

resource "google_bigquery_table" "view_tagging_actions" {
  dataset_id = google_bigquery_dataset.results_dataset.dataset_id
  table_id = "v_tagging_actions"

  deletion_protection = var.terraform_data_deletion_protection

  view {
    use_legacy_sql = false
    query = templatefile("modules/bigquery/views/v_tagging_actions.tpl",
    {
      project = var.project
      dataset = var.dataset
      v_log_tag_history = google_bigquery_table.logging_view_tag_history.table_id
      v_config_infotypes_policytags_map = google_bigquery_table.config_view_infotypes_policytags_map.table_id
    }
    )
  }
  labels = var.default_labels
}

resource "google_bigquery_table" "view_run_summary" {
  dataset_id = google_bigquery_dataset.results_dataset.dataset_id
  table_id = "v_run_summary"

  deletion_protection = var.terraform_data_deletion_protection

  view {
    use_legacy_sql = false
    query = templatefile("modules/bigquery/views/v_run_summary.tpl",
    {
      project = var.project
      dataset = var.dataset
      v_service_calls = google_bigquery_table.view_service_calls.table_id
      v_errors_non_retryable = google_bigquery_table.view_errors_non_retryable.table_id
      inspection_templates_count = var.inspection_templates_count
    }
    )
  }
  labels = var.default_labels
}

resource "google_bigquery_table" "view_run_summary_counts" {
  dataset_id = google_bigquery_dataset.results_dataset.dataset_id
  table_id = "v_run_summary_counts"

  deletion_protection = var.terraform_data_deletion_protection

  view {
    use_legacy_sql = false
    query = templatefile("modules/bigquery/views/v_run_summary_counts.tpl",
    {
      project = var.project
      dataset = var.dataset
      v_run_summary = google_bigquery_table.view_run_summary.table_id
      logging_table = google_bigquery_table.logging_table.table_id
    }
    )
  }
  labels = var.default_labels
}

resource "google_bigquery_table" "view_errors_non_retryable" {
  dataset_id = google_bigquery_dataset.results_dataset.dataset_id
  table_id = "v_errors_non_retryable"

  deletion_protection = var.terraform_data_deletion_protection

  view {
    use_legacy_sql = false
    query = templatefile("modules/bigquery/views/v_errors_non_retryable.tpl",
    {
      project = var.project
      dataset = var.dataset
      logging_table = google_bigquery_table.logging_table.table_id
    }
    )
  }
  labels = var.default_labels
}

resource "google_bigquery_table" "view_errors_retryable" {
  dataset_id = google_bigquery_dataset.results_dataset.dataset_id
  table_id = "v_errors_retryable"

  deletion_protection = var.terraform_data_deletion_protection

  view {
    use_legacy_sql = false
    query = templatefile("modules/bigquery/views/v_errors_retryable.tpl",
    {
      project = var.project
      dataset = var.dataset
      logging_table = google_bigquery_table.logging_table.table_id
    }
    )
  }
  labels = var.default_labels
}

resource "google_bigquery_table" "view_tracking_id_map" {
  dataset_id = google_bigquery_dataset.results_dataset.dataset_id
  table_id = "v_tracking_id_to_table_map"

  deletion_protection = var.terraform_data_deletion_protection

  view {
    use_legacy_sql = false
    query = templatefile("modules/bigquery/views/v_tracking_id_to_table_map.tpl",
    {
      project = var.project
      dataset = var.dataset
      logging_table = google_bigquery_table.logging_table.table_id
    }
    )
  }
  labels = var.default_labels
}

######## CONFIG VIEWS #####################################################################

locals {
  infotypes_policytags_map_select_statements = [for entry in var.created_policy_tags:
  "SELECT '${entry["region"]}' AS region, '${entry["domain"]}' AS domain, '${entry["classification"]}' AS classification, '${entry["info_type"]}' AS info_type, '${entry["policy_tag_id"]}' AS policy_tag"
  ]

  project_domain_map_select_statements = [for entry in var.projects_domains_mapping:
  "SELECT '${entry["project"]}' AS project, '${entry["domain"]}' AS domain"
  ]

  dataset_domain_map_select_statements = length(var.dataset_domains_mapping) == 0 ? ["SELECT '' AS project, '' AS dataset, '' AS domain"] :[for entry in var.dataset_domains_mapping:
  "SELECT '${entry["project"]}' AS project, '${entry["dataset"]}' AS dataset, '${entry["domain"]}' AS domain"
  ]
}

resource "google_bigquery_table" "config_view_infotypes_policytags_map" {
  dataset_id = google_bigquery_dataset.results_dataset.dataset_id
  table_id = "v_config_infotypes_policytags_map"

  deletion_protection = var.terraform_data_deletion_protection

  view {
    use_legacy_sql = false
    query = join(" UNION ALL \r\n", local.infotypes_policytags_map_select_statements)
  }
  labels = var.default_labels
}

resource "google_bigquery_table" "config_view_project_domain_map" {
  dataset_id = google_bigquery_dataset.results_dataset.dataset_id
  table_id = "v_config_projects_domains_map"

  deletion_protection = var.terraform_data_deletion_protection

  view {
    use_legacy_sql = false
    query = join(" UNION ALL \r\n", local.project_domain_map_select_statements)
  }
  labels = var.default_labels
}

resource "google_bigquery_table" "config_view_dataset_domain_map" {
  dataset_id = google_bigquery_dataset.results_dataset.dataset_id
  table_id = "v_config_datasets_domains_map"

  deletion_protection = var.terraform_data_deletion_protection

  view {
    use_legacy_sql = false
    query = join(" UNION ALL \r\n", local.dataset_domain_map_select_statements)
  }
  labels = var.default_labels
}

