# Everything this service owns, in whichever environment you point it at.
#
# One config serves both. The environment is chosen at the command line: the backend's
# bucket picks the state, envs/<env>.tfvars picks the values. Nothing
# environment-specific belongs in this file.

locals {
  # Facts about this service, identical in every environment.
  topic_name        = "mod-notify"
  subscription_name = "mod-notification-handler"

  halon_secret_name     = "HALON_CREDS"
  archival_email_secret = "mod-notification-archival-email"
  mod_reply_to_secret   = "mod-notification-mod-reply-to"

  labels = {
    arxiv-system    = "eust"
    arxiv-subsystem = "eust-modapi"
  }

  service_account_id = "mod-notification-handler"

  # Shared by all three jobs. Change the database here and every job picks it up.
  shared_env_vars = {
    ENV             = var.env_name
    GCP_PROJECT_ID  = var.project_id
    SEND_EMAILS     = title(tostring(var.send_emails))
    REDIRECT_EMAILS = title(tostring(var.redirect_emails))
  }

  shared_secret_env_vars = merge(
    {
      CLASSIC_DB_URI = var.db_secret_name
      HALON_CREDS    = local.halon_secret_name
      ARCHIVAL_EMAIL = local.archival_email_secret
      MOD_REPLY_TO   = local.mod_reply_to_secret
    },
    # Omitted entirely rather than set empty when an environment has no redirect
    # address — the app reads it as Optional[str] and "" is not None.
    var.redirect_recipient_secret == null ? {} : { REDIRECT_RECIPIENT = var.redirect_recipient_secret },
  )
}

# ---------------------------------------------------------------------------
# Service account
# ---------------------------------------------------------------------------

resource "google_service_account" "job" {
  account_id   = local.service_account_id
  project      = var.project_id
  display_name = "mod-notification-handler"
  description  = "handles sending notifications to moderators"
}

resource "google_project_iam_member" "job" {
  for_each = toset([
    "roles/cloudsql.client",              # connect to the classic DB
    "roles/pubsub.subscriber",            # pull from the subscription
    "roles/run.invoker",                  # Cloud Scheduler invokes the job as this SA
    "roles/secretmanager.secretAccessor", # read the DB URI and SMTP creds
    "roles/eventarc.eventReceiver",       # new_subs: receive events from the Eventarc trigger
  ])

  project = var.project_id
  role    = each.value
  member  = "serviceAccount:${google_service_account.job.email}"
}

# ---------------------------------------------------------------------------
# Pub sub
# ---------------------------------------------------------------------------

# modapi publishes here when an email notification should be sent.
resource "google_pubsub_topic" "mod_notify" {
  name    = local.topic_name
  project = var.project_id
  labels  = local.labels
}

resource "google_pubsub_subscription" "mod_actions" {
  name    = local.subscription_name
  project = var.project_id
  topic   = google_pubsub_topic.mod_notify.id
  labels  = local.labels

  # Long enough for a full batch to be pulled, rendered, and sent before redelivery.
  ack_deadline_seconds = 600

  enable_exactly_once_delivery = true
  message_retention_duration   = "86400s"

  # Empty ttl means the subscription never expires on its own.
  expiration_policy {
    ttl = ""
  }

  retry_policy {
    minimum_backoff = "10s"
    maximum_backoff = "600s"
  }
}

# ---------------------------------------------------------------------------
# Jobs
# ---------------------------------------------------------------------------

# One Cloud Run job per entry in var.jobs. They share one container image and differ
# only by command/args, schedule, and timeout.
resource "google_cloud_run_v2_job" "jobs" {
  for_each = var.jobs

  name     = each.value.job_name
  project  = var.project_id
  location = var.region
  labels   = local.labels

  template {
    parallelism = 1
    task_count  = 1

    # Executions carry their own copy of the labels, separate from the job's. gcloud set
    # both on the live jobs; dropping these would strip them from every execution.
    labels = local.labels

    template {
      service_account       = google_service_account.job.email
      max_retries           = each.value.max_retries
      timeout               = "${each.value.timeout_seconds}s"
      execution_environment = "EXECUTION_ENVIRONMENT_GEN2"

      # Attaches the existing Cloud SQL instance, which another config owns. This is the
      # v2 spelling; the live jobs were created with the v1
      # `run.googleapis.com/cloudsql-instances` annotation, and the provider reports the
      # two as equivalent — confirmed by a clean plan in both environments.
      volumes {
        name = "cloudsql"
        cloud_sql_instance {
          instances = [var.cloudsql_instance]
        }
      }

      containers {
        # Matches the name gcloud generated on the live jobs. Import will fail to
        # converge if this differs.
        name  = "${each.value.job_name}-1"
        image = var.image

        # Always set explicitly — no job relies on the image's CMD.
        command = each.value.command
        args    = each.value.args

        # Two dynamic blocks of the same type concatenate — plain vars first, then the
        # secret-backed ones. In both, a job's own entry overrides the shared value for
        # that one key and inherits the rest, so the database and mail credentials stay
        # defined once.
        dynamic "env" {
          for_each = merge(local.shared_env_vars, each.value.env_vars)
          content {
            name  = env.key
            value = env.value
          }
        }

        dynamic "env" {
          for_each = merge(local.shared_secret_env_vars, each.value.secret_env_vars)
          content {
            name = env.key
            value_source {
              secret_key_ref {
                secret  = env.value
                version = "latest"
              }
            }
          }
        }

        volume_mounts {
          name       = "cloudsql"
          mount_path = "/cloudsql"
        }

        resources {
          limits = {
            cpu    = "1000m"
            memory = "512Mi"
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      client,
      client_version,
    ]
  }
}

# One scheduler per job, firing it on its own cron.
resource "google_cloud_scheduler_job" "jobs" {
  for_each = var.jobs

  name        = "${each.value.job_name}-scheduler-trigger"
  project     = var.project_id
  region      = var.region
  description = "Runs the ${each.value.job_name} Cloud Run job."

  schedule         = each.value.schedule
  time_zone        = each.value.time_zone
  attempt_deadline = "180s"

  retry_config {
    min_backoff_duration = "5s"
    max_backoff_duration = "3600s"
    max_doublings        = 5
    max_retry_duration   = "0s"
  }

  http_target {
    http_method = "POST"

    # Triggers one execution of the job. The Run Admin API returns immediately, which
    # is why the 180s attempt deadline can be shorter than the job's own timeout.
    uri = "https://${var.region}-run.googleapis.com/apis/run.googleapis.com/v1/namespaces/${var.project_id}/jobs/${google_cloud_run_v2_job.jobs[each.key].name}:run"

    # No headers block: Cloud Scheduler sets User-Agent itself. `gcloud describe` reports
    # it, but it isn't user-managed, so declaring it here creates a diff for nothing.

    # The job's own service account holds roles/run.invoker, so it can invoke itself.
    oauth_token {
      service_account_email = google_service_account.job.email
      scope                 = "https://www.googleapis.com/auth/cloud-platform"
    }
  }
}


# ---------------------------------------------------------------------------
# new_subs — a Cloud Run service, not a job
# ---------------------------------------------------------------------------
# Pub/Sub delivers one message per new submission, so this one is pushed to rather than
# woken on a schedule.

# The service exists where either var.new_subs_topic or var.autohold_release_topic is set.
# Each topic's trigger follows its own variable, so an environment can listen to just one.

locals {
  new_subs_count         = max(local.submit_info_count, local.autohold_release_count)
  new_subs_name          = "mod-notify-new-submission"
  submit_info_count      = var.new_subs_topic == null ? 0 : 1
  autohold_release_count = var.autohold_release_topic == null ? 0 : 1
}

data "google_project" "this" {
  project_id = var.project_id
}

resource "google_cloud_run_v2_service" "new_subs" {
  count = local.new_subs_count

  name     = local.new_subs_name
  project  = var.project_id
  location = var.region
  labels   = local.labels

  ingress = "INGRESS_TRAFFIC_INTERNAL_ONLY"

  deletion_protection = false

  template {
    service_account = google_service_account.job.email
    labels          = local.labels

    scaling {
      min_instance_count = 0
      max_instance_count = 5
    }

    volumes {
      name = "cloudsql"
      cloud_sql_instance {
        instances = [var.cloudsql_instance]
      }
    }

    containers {
      image = var.image

      # functions-framework serves the handler. No --port: it reads PORT from the
      # environment, which Cloud Run sets.
      command = ["functions-framework"]
      args = [
        "--target=handle_new_submission",
        "--source=app/new_subs/main.py",
        "--signature-type=cloudevent",
      ]

      # PYTHONPATH is required, not decoration: --source loads main.py by path and does
      # not put the working directory on sys.path, so `import app.shared...` fails without it.
      #
      # var.new_subs_env_vars overrides the shared values for this service only, as a job's
      # env_vars does for that job.
      dynamic "env" {
        for_each = merge(local.shared_env_vars, { PYTHONPATH = "/app" }, var.new_subs_env_vars)
        content {
          name  = env.key
          value = env.value
        }
      }

      dynamic "env" {
        for_each = local.shared_secret_env_vars
        content {
          name = env.key
          value_source {
            secret_key_ref {
              secret  = env.value
              version = "latest"
            }
          }
        }
      }

      volume_mounts {
        name       = "cloudsql"
        mount_path = "/cloudsql"
      }

      # Measured 2026-09-23: 72 MB resident after imports, and a request adds almost nothing.
      resources {
        limits = {
          cpu    = "1000m"
          memory = "256Mi"
        }

        cpu_idle = true
      }
    }
  }
}

# Eventarc creates and owns the subscription on the topic, and deletes it with the trigger.
resource "google_eventarc_trigger" "new_subs" {
  count = local.submit_info_count

  name     = "${local.new_subs_name}-trigger"
  project  = var.project_id
  location = var.region
  labels   = local.labels

  matching_criteria {
    attribute = "type"
    value     = "google.cloud.pubsub.topic.v1.messagePublished"
  }

  transport {
    pubsub {
      topic = var.new_subs_topic
    }
  }

  destination {
    cloud_run_service {
      service = google_cloud_run_v2_service.new_subs[0].name
      region  = var.region
      path    = "/"
    }
  }

  service_account = google_service_account.job.email
}

# modapi publishes here when an auto-held submission is released. Unlike submit-info, this repo owns it.
resource "google_pubsub_topic" "autohold_release" {
  count = local.autohold_release_count

  name    = var.autohold_release_topic
  project = var.project_id
  labels  = local.labels
}

# Same service and service account as the submit-info trigger, so no new invoker or receiver role is needed.
resource "google_eventarc_trigger" "autohold_release" {
  count = local.autohold_release_count

  name     = "${local.new_subs_name}-autohold-release-trigger"
  project  = var.project_id
  location = var.region
  labels   = local.labels

  matching_criteria {
    attribute = "type"
    value     = "google.cloud.pubsub.topic.v1.messagePublished"
  }

  transport {
    pubsub {
      topic = google_pubsub_topic.autohold_release[0].id
    }
  }

  destination {
    cloud_run_service {
      service = google_cloud_run_v2_service.new_subs[0].name
      region  = var.region
      path    = "/"
    }
  }

  service_account = google_service_account.job.email
}

# Eventarc's Pub/Sub transport mints OIDC tokens as the trigger's service account, so the
# Pub/Sub service agent has to be allowed to impersonate it.
resource "google_service_account_iam_member" "pubsub_token_creator" {
  count = local.new_subs_count

  service_account_id = google_service_account.job.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:service-${data.google_project.this.number}@gcp-sa-pubsub.iam.gserviceaccount.com"
}
