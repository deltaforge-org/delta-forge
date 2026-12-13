# DeltaForge on GCP - compute workers (docs/design/compute-single-entry-plan.md
# E14, E16, 4.17).
#
# One Cloud Run worker pool for the default pool: no endpoint, no autoscaling of
# its own ("Worker pools don't automatically scale"). A worker polls the control
# plane for work and uploads its answers over connections it opens itself, and
# accepts none. delta-forge-scaler, a worker pool of one instance below, reads
# the target the control plane publishes (GET /api/v1/fleet/scale-target) and
# sets the workers' manual instance count: up at once, down only after the
# target has been lower for five minutes, nothing while no target is published.
# Cloud Run chooses which instance stops on a lower count; the target never
# falls while any worker holds work, so the one it stops is idle.
#
# Every worker runs as the compute service account and joins with an identity
# token of it whose audience binds it to one admission (plan 6b.4); the control
# plane admits that account for the default pool only (DELTA_FORGE_POOL_IDENTITIES
# on the platform VM). No join secret exists. Each start names itself
# worker::default:<hostname>-<start id> (E13, L3).
#
# Workers and the scaler reach the control plane over the VPC (Direct VPC
# egress into the platform's subnet) at the platform VM's internal address on
# :3000, plain HTTP on the trusted network, because the public endpoint is
# self-signed until custom_domain is set.
#
# With compute_workers = false this file is inert and the platform VM keeps its
# workers itself (see startup-script.sh.tftpl).

locals {
  workers           = var.compute_workers ? 1 : 0
  scaler            = var.compute_workers && var.scale_target_token != "" ? 1 : 0
  compute_pool_name = "${var.name_prefix}-compute"
  # The control plane on the VPC, for the workers and the scaler.
  internal_control_plane_url = "http://${google_compute_instance.this.network_interface[0].network_ip}:3000/api/v1"
}

# ----------------------------- The workers ---------------------------------
resource "google_service_account" "compute" {
  count        = local.workers
  account_id   = substr("${var.name_prefix}-compute", 0, 30)
  display_name = "DeltaForge compute workers"
}

# Workers execute queries and touch the lake directly.
resource "google_storage_bucket_iam_member" "compute_tables" {
  count  = local.workers
  bucket = google_storage_bucket.tables.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.compute[0].email}"
}

resource "google_project_iam_member" "compute_artifact_reader" {
  count   = local.workers
  project = var.project_id
  role    = "roles/artifactregistry.reader"
  member  = "serviceAccount:${google_service_account.compute[0].email}"
}

# The node secret store (credentials::node_store): the data secrets a
# statement needs live in Secret Manager under this prefix. The workers read
# them with their own identity (accessor, that prefix only); the platform
# writes them. A permission token carries references only.
data "google_project" "this" {
  project_id = var.project_id
}

locals {
  node_secrets_prefix = "delta_forge_node"
  node_secrets_names  = "projects/${data.google_project.this.number}/secrets/${local.node_secrets_prefix}_"
}

resource "google_project_iam_member" "compute_node_secrets" {
  count   = local.workers
  project = var.project_id
  role    = "roles/secretmanager.secretAccessor"
  member  = "serviceAccount:${google_service_account.compute[0].email}"
  condition {
    title      = "deltaforge-node-secrets-read"
    expression = "resource.name.startsWith(\"${local.node_secrets_names}\")"
  }
}

# Creating and listing secrets is checked on the project, so the platform's
# grant names the project too; everything else is held to the prefix.
resource "google_project_iam_member" "platform_node_secrets" {
  count   = local.workers
  project = var.project_id
  role    = "roles/secretmanager.admin"
  member  = "serviceAccount:${google_service_account.this.email}"
  condition {
    title      = "deltaforge-node-secrets-write"
    expression = "resource.type == \"cloudresourcemanager.googleapis.com/Project\" || resource.name.startsWith(\"${local.node_secrets_names}\")"
  }
}

# The platform VM accepts the workers' and the scaler's connections on :3000
# from the subnet their Direct VPC egress uses, never the public internet.
resource "google_compute_firewall" "internal_control_plane" {
  count     = local.workers
  name      = "${var.name_prefix}-allow-internal-control-plane"
  network   = google_compute_network.this.id
  direction = "INGRESS"
  allow {
    protocol = "tcp"
    ports    = ["3000"]
  }
  source_ranges = [google_compute_subnetwork.this.ip_cidr_range]
  target_tags   = ["${var.name_prefix}-platform"]
}

resource "google_cloud_run_v2_worker_pool" "compute" {
  count               = local.workers
  name                = local.compute_pool_name
  location            = var.region
  deletion_protection = false

  # The scaler owns the count once the pool exists; this is the count it is
  # created with.
  scaling {
    scaling_mode          = "MANUAL"
    manual_instance_count = var.compute_min_nodes
  }

  template {
    service_account = google_service_account.compute[0].email
    vpc_access {
      network_interfaces {
        network    = google_compute_network.this.id
        subnetwork = google_compute_subnetwork.this.id
      }
      egress = "PRIVATE_RANGES_ONLY"
    }
    containers {
      image = var.compute_image
      resources {
        limits = {
          cpu    = var.compute_cpu
          memory = var.compute_memory
        }
      }
      env {
        name  = "CONTROL_PLANE_URL"
        value = local.internal_control_plane_url
      }
      env {
        name  = "DELTA_FORGE_POOL"
        value = "default"
      }
      env {
        name  = "DELTA_FORGE_NODE_IDENTITY_PLATFORM"
        value = "gcp"
      }
      # Where the node resolves the references its tokens carry
      # (compute_node_secrets above).
      env {
        name  = "DELTA_FORGE_NODE_SECRETS"
        value = "gcpsm:${var.project_id}:${local.node_secrets_prefix}"
      }
      # Cloud Run allows 10 s between SIGTERM and SIGKILL, worker pools included,
      # so a worker the platform stops drains within that (plan 6.3).
      env {
        name  = "DELTA_FORGE_DRAIN_SECS"
        value = "8"
      }
      # The node's health listener, inside the instance only.
      env {
        name  = "BIND_HOST"
        value = "0.0.0.0"
      }
      env {
        name  = "BIND_PORT"
        value = "8080"
      }
      env {
        name  = "HOME"
        value = "/tmp"
      }
      # Query spill in a folder of its own, capped (plan 0.3c). The instance's
      # file system is in its memory, so the cap is set, not taken from free
      # space: 70% of an in-memory folder would let spill take the memory the
      # queries need.
      env {
        name  = "DELTA_FORGE_SPILL_DIR"
        value = "/tmp/delta-forge-spill"
      }
      env {
        name  = "DELTA_FORGE_SPILL_MAX_BYTES"
        value = tostring(var.compute_spill_max_bytes)
      }
      env {
        name  = "DELTA_FORGE_CLOUD"
        value = "gcp"
      }
    }
  }

  lifecycle {
    # The scaler sets the count; the client fields record its API calls.
    ignore_changes = [
      scaling[0].manual_instance_count,
      client,
      client_version,
    ]
  }

  depends_on = [
    google_project_service.this,
    google_storage_bucket_iam_member.compute_tables,
    google_project_iam_member.compute_artifact_reader,
    google_project_iam_member.compute_node_secrets,
    google_compute_firewall.internal_control_plane,
  ]
}

# ----------------------------- The applier ---------------------------------
# The token the scaler presents to the target endpoint: a personal access token
# whose one scope is fleet:scale-target. It can only be made once the control
# plane is up, so scale_target_token is empty on the first apply (no scaler
# runs and the workers keep compute_min_nodes) and set on the next.
resource "google_secret_manager_secret" "scale_target_token" {
  count     = local.scaler
  secret_id = "${var.name_prefix}-scale-target-token"
  replication {
    auto {}
  }
  depends_on = [google_project_service.this]
}

resource "google_secret_manager_secret_version" "scale_target_token" {
  count       = local.scaler
  secret      = google_secret_manager_secret.scale_target_token[0].id
  secret_data = var.scale_target_token
}

resource "google_service_account" "scaler" {
  count        = local.scaler
  account_id   = substr("${var.name_prefix}-scaler", 0, 30)
  display_name = "DeltaForge scaler"
}

resource "google_secret_manager_secret_iam_member" "scaler_token" {
  count     = local.scaler
  secret_id = google_secret_manager_secret.scale_target_token[0].id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.scaler[0].email}"
}

# Reading and patching the worker pool's instance count. Granted on the project
# because the provider documents no IAM resource scoped to one worker pool
# (unverified that none exists); the scaler only ever names the pool in
# DELTA_FORGE_SCALER_POOLS.
resource "google_project_iam_member" "scaler_run_developer" {
  count   = local.scaler
  project = var.project_id
  role    = "roles/run.developer"
  member  = "serviceAccount:${google_service_account.scaler[0].email}"
}

# Updating a worker pool may require acting as its runtime service account.
resource "google_service_account_iam_member" "scaler_actas_compute" {
  count              = local.scaler
  service_account_id = google_service_account.compute[0].name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.scaler[0].email}"
}

resource "google_project_iam_member" "scaler_artifact_reader" {
  count   = local.scaler
  project = var.project_id
  role    = "roles/artifactregistry.reader"
  member  = "serviceAccount:${google_service_account.scaler[0].email}"
}

resource "google_cloud_run_v2_worker_pool" "scaler" {
  count               = local.scaler
  name                = "${var.name_prefix}-scaler"
  location            = var.region
  deletion_protection = false

  # One scaler at a time.
  scaling {
    scaling_mode          = "MANUAL"
    manual_instance_count = 1
  }

  template {
    service_account = google_service_account.scaler[0].email
    vpc_access {
      network_interfaces {
        network    = google_compute_network.this.id
        subnetwork = google_compute_subnetwork.this.id
      }
      egress = "PRIVATE_RANGES_ONLY"
    }
    containers {
      image = var.scaler_image
      resources {
        limits = {
          cpu    = "1"
          memory = "512Mi"
        }
      }
      env {
        name  = "CONTROL_PLANE_URL"
        value = local.internal_control_plane_url
      }
      env {
        name  = "DELTA_FORGE_SCALER_BACKEND"
        value = "cloud-run"
      }
      env {
        name  = "DELTA_FORGE_SCALER_POOLS"
        value = "default=${local.compute_pool_name}"
      }
      env {
        name  = "DELTA_FORGE_GCP_PROJECT"
        value = var.project_id
      }
      env {
        name  = "DELTA_FORGE_GCP_REGION"
        value = var.region
      }
      env {
        name = "DELTA_FORGE_SCALE_TARGET_TOKEN"
        value_source {
          secret_key_ref {
            secret  = google_secret_manager_secret.scale_target_token[0].secret_id
            version = "latest"
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [client, client_version]
  }

  depends_on = [
    google_cloud_run_v2_worker_pool.compute,
    google_secret_manager_secret_version.scale_target_token,
    google_secret_manager_secret_iam_member.scaler_token,
    google_project_iam_member.scaler_run_developer,
    google_service_account_iam_member.scaler_actas_compute,
    google_project_iam_member.scaler_artifact_reader,
  ]
}
