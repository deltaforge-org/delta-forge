# DeltaForge on GCP - single Platform node, fully self-contained.
#
# Provisions and bootstraps DeltaForge with no manual steps:
#   - Cloud SQL for PostgreSQL          -> the catalog (TLS enforced)
#   - Cloud Storage bucket              -> Delta/zone table data (object store)
#   - Secret Manager                    -> generated secrets
#   - Compute Engine VM (Ubuntu)        -> the Platform container (headless) +
#                                          a Caddy sidecar terminating HTTPS,
#                                          with a persistent disk for /data and a
#                                          service account that reads the bucket
#                                          (GCS via ADC) and the secrets
#   - Static external IP                -> stable address for DNS / certs
#
# This is the GCP analogue of deploy/azure/main.bicep; the container env contract
# is identical. The VM uses ambient credentials (the attached service account)
# for both GCS and Secret Manager, so no storage keys are stored anywhere.

locals {
  admin_password    = var.admin_password != "" ? var.admin_password : random_password.admin.result
  engineer_password = var.engineer_password != "" ? var.engineer_password : random_password.engineer.result

  # Endpoint advertised to clients and used by Caddy for its certificate.
  served_host = var.custom_domain != "" ? var.custom_domain : google_compute_address.this.address
  public_url  = var.enable_https ? "https://${local.served_host}" : "http://${google_compute_address.this.address}:3031"

  # Cloud SQL IAM sign-in (catalog_auth = "iam", plan 6b.6): the platform
  # service account is the database user, named by its email without the
  # .gserviceaccount.com suffix. The URL names it (percent-encoded, it holds an
  # @) and no password; each connection signs in with the VM's access token.
  catalog_iam = var.catalog_auth == "iam"
  iam_db_user = trimsuffix(google_service_account.this.email, ".gserviceaccount.com")
  db_url = (local.catalog_iam
    ? "postgres://${urlencode(local.iam_db_user)}@${google_sql_database_instance.this.public_ip_address}:5432/deltaforge?sslmode=require"
  : "postgres://dfadmin:${random_password.pg.result}@${google_sql_database_instance.this.public_ip_address}:5432/deltaforge?sslmode=require")
  # psql for the one-time grant of the IAM user, at the server's major version.
  psql_image = "mirror.gcr.io/library/postgres:${trimprefix(var.db_version, "POSTGRES_")}-alpine"

  smtp_configured       = var.smtp_host != ""
  google_sso_configured = var.sso_google_client_id != ""
  google_sso_has_secret = var.sso_google_client_id != "" && var.sso_google_client_secret != ""

  apis = [
    "compute.googleapis.com",
    "sqladmin.googleapis.com",
    "secretmanager.googleapis.com",
    "storage.googleapis.com",
    # Cloud Run: the compute workers' worker pool and delta-forge-scaler.
    "run.googleapis.com",
  ]
}

resource "google_project_service" "this" {
  for_each           = toset(local.apis)
  project            = var.project_id
  service            = each.value
  disable_on_destroy = false
}

# ----------------------------- Generated secrets ---------------------------
resource "random_password" "admin" {
  length  = 24
  special = true
  # min_special = 1 is LOAD-BEARING: the headless bootstrap rejects an
  # all-alphanumeric admin password ("must contain at least one non-alphanumeric
  # symbol") and the platform crash-loops. special = true only PERMITS symbols;
  # without min_special the generator can (and did) produce an alnum-only string.
  # override_special is restricted to URL/shell-safe unreserved chars so the
  # password is safe as an env var and in any URL.
  min_special      = 1
  override_special = "-_.~"
}
resource "random_password" "engineer" {
  length           = 24
  special          = true
  min_special      = 1
  override_special = "-_.~"
}
resource "random_password" "pg" {
  length           = 24
  special          = true
  override_special = "-_.~"
}

# The master secret that seals the catalog's stored credentials
# (credentials::sealing). Generated once and kept in Terraform state and in
# Secret Manager; replacing it makes every stored credential unreadable.
resource "random_password" "secret_store_key" {
  length  = 64
  special = false
  lifecycle {
    prevent_destroy = true
  }
}

# ----------------------------- Networking ----------------------------------
resource "google_compute_network" "this" {
  name                    = "${var.name_prefix}-net"
  auto_create_subnetworks = false
  depends_on              = [google_project_service.this]
}

resource "google_compute_subnetwork" "this" {
  name          = "${var.name_prefix}-subnet"
  ip_cidr_range = "10.42.0.0/24"
  region        = var.region
  network       = google_compute_network.this.id
}

resource "google_compute_address" "this" {
  name       = "${var.name_prefix}-ip"
  region     = var.region
  depends_on = [google_project_service.this]
}

resource "google_compute_firewall" "web" {
  name      = "${var.name_prefix}-allow-web"
  network   = google_compute_network.this.id
  direction = "INGRESS"
  allow {
    protocol = "tcp"
    ports    = var.enable_https ? ["80", "443"] : ["3000", "3031"]
  }
  source_ranges = ["0.0.0.0/0"]
  target_tags   = ["${var.name_prefix}-platform"]
}

# SSH only via Identity-Aware Proxy (no public SSH surface).
resource "google_compute_firewall" "ssh_iap" {
  name      = "${var.name_prefix}-allow-ssh-iap"
  network   = google_compute_network.this.id
  direction = "INGRESS"
  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
  source_ranges = ["35.235.240.0/20"]
  target_tags   = ["${var.name_prefix}-platform"]
}

# ----------------------------- PostgreSQL ----------------------------------
resource "google_sql_database_instance" "this" {
  name                = "${var.name_prefix}-pg"
  database_version    = var.db_version
  region              = var.region
  deletion_protection = false
  depends_on          = [google_project_service.this]

  settings {
    tier = var.db_tier
    # ENTERPRISE (not the newer default ENTERPRISE_PLUS): ENTERPRISE_PLUS rejects
    # custom (db-custom-*) tiers and demands db-perf-optimized-N-* machines. The
    # ENTERPRISE edition accepts the custom tier above and is the right fit for a
    # single-instance catalog.
    edition           = "ENTERPRISE"
    availability_type = "ZONAL"
    disk_size         = var.db_disk_gb
    disk_type         = "PD_SSD"
    backup_configuration {
      enabled = true
    }
    # IAM database authentication, only when catalog_auth = "iam", so an
    # existing deployment's instance keeps its flags (a flag change restarts it).
    dynamic "database_flags" {
      for_each = local.catalog_iam ? [1] : []
      content {
        name  = "cloudsql.iam_authentication"
        value = "on"
      }
    }
    ip_configuration {
      ipv4_enabled = true
      ssl_mode     = "ENCRYPTED_ONLY"
      authorized_networks {
        name  = "platform-vm"
        value = google_compute_address.this.address
      }
    }
  }
}

resource "google_sql_database" "this" {
  name     = "deltaforge"
  instance = google_sql_database_instance.this.name
}

resource "google_sql_user" "this" {
  name     = "dfadmin"
  instance = google_sql_database_instance.this.name
  password = random_password.pg.result
}

# catalog_auth = "iam": the platform service account as a database user. Its
# privileges (connect, create the deltaforge schema) are granted by dfadmin in
# the startup script before the platform starts. ABANDON: Cloud SQL cannot
# delete a Postgres user that holds grants.
resource "google_sql_user" "platform_iam" {
  count           = local.catalog_iam ? 1 : 0
  name            = local.iam_db_user
  instance        = google_sql_database_instance.this.name
  type            = "CLOUD_IAM_SERVICE_ACCOUNT"
  deletion_policy = "ABANDON"
}

# Sign in with IAM database authentication (cloudsql.instances.login).
resource "google_project_iam_member" "platform_sql_instance_user" {
  count   = local.catalog_iam ? 1 : 0
  project = var.project_id
  role    = "roles/cloudsql.instanceUser"
  member  = "serviceAccount:${google_service_account.this.email}"
}

# ----------------------------- Storage -------------------------------------
# Delta/zone table data. The engine reaches it via the VM service account (ADC);
# the gs:// URL is an output the operator uses when creating a zone.
resource "google_storage_bucket" "tables" {
  name                        = "${var.name_prefix}-tables-${var.project_id}"
  location                    = var.region
  force_destroy               = false
  uniform_bucket_level_access = true
  depends_on                  = [google_project_service.this]
}

# ----------------------------- Service account -----------------------------
resource "google_service_account" "this" {
  account_id   = "${var.name_prefix}-platform"
  display_name = "DeltaForge Platform node"
  depends_on   = [google_project_service.this]
}

resource "google_storage_bucket_iam_member" "tables" {
  bucket = google_storage_bucket.tables.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.this.email}"
}

# The platform image lives in Artifact Registry (copied from ECR), so the
# platform service account must be able to pull it. Without this, the startup
# script's docker pull 403s ("artifactregistry.repositories.downloadArtifacts
# denied") and, under set -e, the whole bootstrap aborts before the container
# starts. Reader at project scope; harmless for public / ghcr images.
resource "google_project_iam_member" "platform_artifact_reader" {
  project = var.project_id
  role    = "roles/artifactregistry.reader"
  member  = "serviceAccount:${google_service_account.this.email}"
}

# ----------------------------- Secret Manager ------------------------------
resource "google_secret_manager_secret" "license" {
  secret_id = "${var.name_prefix}-license-key"
  replication {
    auto {}
  }
  depends_on = [google_project_service.this]
}
resource "google_secret_manager_secret_version" "license" {
  secret = google_secret_manager_secret.license.id
  # GCP secret versions cannot be empty, so store a sentinel when no license is
  # supplied; the startup script clears it to empty and the platform then
  # auto-provisions a Community license from its instance identity.
  secret_data = var.license_key != "" ? var.license_key : "auto-provision"
}

resource "google_secret_manager_secret" "admin_pw" {
  secret_id = "${var.name_prefix}-admin-password"
  replication {
    auto {}
  }
  depends_on = [google_project_service.this]
}
resource "google_secret_manager_secret_version" "admin_pw" {
  secret      = google_secret_manager_secret.admin_pw.id
  secret_data = local.admin_password
}

resource "google_secret_manager_secret" "engineer_pw" {
  secret_id = "${var.name_prefix}-engineer-password"
  replication {
    auto {}
  }
  depends_on = [google_project_service.this]
}
resource "google_secret_manager_secret_version" "engineer_pw" {
  secret      = google_secret_manager_secret.engineer_pw.id
  secret_data = local.engineer_password
}

resource "google_secret_manager_secret" "db_url" {
  secret_id = "${var.name_prefix}-db-url"
  replication {
    auto {}
  }
  depends_on = [google_project_service.this]
}
resource "google_secret_manager_secret_version" "db_url" {
  secret      = google_secret_manager_secret.db_url.id
  secret_data = local.db_url
}

resource "google_secret_manager_secret" "secret_store_key" {
  secret_id = "${var.name_prefix}-secret-store-key"
  replication {
    auto {}
  }
  depends_on = [google_project_service.this]
}
resource "google_secret_manager_secret_version" "secret_store_key" {
  secret      = google_secret_manager_secret.secret_store_key.id
  secret_data = random_password.secret_store_key.result
}

# catalog_auth = "iam": the dfadmin password, read only by the startup script
# to grant the IAM user its privileges; never passed to the platform container.
resource "google_secret_manager_secret" "db_admin_pw" {
  count     = local.catalog_iam ? 1 : 0
  secret_id = "${var.name_prefix}-db-admin-password"
  replication {
    auto {}
  }
  depends_on = [google_project_service.this]
}
resource "google_secret_manager_secret_version" "db_admin_pw" {
  count       = local.catalog_iam ? 1 : 0
  secret      = google_secret_manager_secret.db_admin_pw[0].id
  secret_data = random_password.pg.result
}

resource "google_secret_manager_secret" "smtp_pw" {
  count     = local.smtp_configured ? 1 : 0
  secret_id = "${var.name_prefix}-smtp-password"
  replication {
    auto {}
  }
  depends_on = [google_project_service.this]
}
resource "google_secret_manager_secret_version" "smtp_pw" {
  count       = local.smtp_configured ? 1 : 0
  secret      = google_secret_manager_secret.smtp_pw[0].id
  secret_data = var.smtp_password
}

resource "google_secret_manager_secret" "sso_google_secret" {
  count     = local.google_sso_has_secret ? 1 : 0
  secret_id = "${var.name_prefix}-sso-google-client-secret"
  replication {
    auto {}
  }
  depends_on = [google_project_service.this]
}
resource "google_secret_manager_secret_version" "sso_google_secret" {
  count       = local.google_sso_has_secret ? 1 : 0
  secret      = google_secret_manager_secret.sso_google_secret[0].id
  secret_data = var.sso_google_client_secret
}

resource "google_secret_manager_secret" "registry" {
  count     = var.registry_credentials != null ? 1 : 0
  secret_id = "${var.name_prefix}-registry-credentials"
  replication {
    auto {}
  }
  depends_on = [google_project_service.this]
}
resource "google_secret_manager_secret_version" "registry" {
  count       = var.registry_credentials != null ? 1 : 0
  secret      = google_secret_manager_secret.registry[0].id
  secret_data = jsonencode(var.registry_credentials)
}

# Grant the VM service account read access to exactly the secrets it needs.
resource "google_secret_manager_secret_iam_member" "access" {
  for_each = merge(
    {
      license          = google_secret_manager_secret.license.id
      admin_pw         = google_secret_manager_secret.admin_pw.id
      engineer_pw      = google_secret_manager_secret.engineer_pw.id
      db_url           = google_secret_manager_secret.db_url.id
      secret_store_key = google_secret_manager_secret.secret_store_key.id
    },
    local.smtp_configured ? { smtp_pw = google_secret_manager_secret.smtp_pw[0].id } : {},
    local.catalog_iam ? { db_admin_pw = google_secret_manager_secret.db_admin_pw[0].id } : {},
    local.google_sso_has_secret ? { sso_google = google_secret_manager_secret.sso_google_secret[0].id } : {},
    var.registry_credentials != null ? { registry = google_secret_manager_secret.registry[0].id } : {},
  )
  secret_id = each.value
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.this.email}"
}

# ----------------------------- Compute -------------------------------------
resource "google_compute_disk" "data" {
  name       = "${var.name_prefix}-data"
  type       = "pd-ssd"
  zone       = var.zone
  size       = var.data_disk_gb
  depends_on = [google_project_service.this]
}

resource "google_compute_instance" "this" {
  name         = "${var.name_prefix}-platform"
  machine_type = var.machine_type
  zone         = var.zone
  tags         = ["${var.name_prefix}-platform"]

  boot_disk {
    initialize_params {
      image = "ubuntu-os-cloud/ubuntu-2204-lts"
      size  = 30
    }
  }

  attached_disk {
    source      = google_compute_disk.data.id
    device_name = "deltaforge-data"
  }

  network_interface {
    subnetwork = google_compute_subnetwork.this.id
    access_config {
      nat_ip = google_compute_address.this.address
    }
  }

  service_account {
    email  = google_service_account.this.email
    scopes = ["cloud-platform"]
  }

  metadata = {
    startup-script = templatefile("${path.module}/startup-script.sh.tftpl", {
      project_id     = var.project_id
      image          = var.image
      caddy_image    = var.caddy_image
      enable_https   = var.enable_https
      caddy_domain   = local.served_host
      caddy_internal = var.custom_domain == "" ? "--internal-certs" : ""
      admin_email    = var.admin_email
      engineer_email = var.engineer_email
      public_url     = local.public_url
      # compute_workers -> the Cloud Run worker pool serves (compute-workers.tf)
      # and the platform keeps no worker; otherwise the platform's local applier
      # keeps its own workers on this VM. Either way the control plane only
      # publishes the target.
      autospawn = var.compute_workers ? "0" : "1"
      # With the Cloud Run worker pool the nodes resolve their references from
      # Secret Manager (compute-workers.tf); with local workers on this VM they
      # ask the control plane, which an empty value means.
      node_secrets      = var.compute_workers ? "gcpsm:${var.project_id}:${local.node_secrets_prefix}" : ""
      scaling_min_nodes = tostring(var.compute_min_nodes)
      scaling_max_nodes = tostring(var.compute_max_nodes)
      # The one identity the default pool admits (E13): the workers' service
      # account. Empty with compute_workers off: local workers join with a
      # launch token from the applier.
      pool_identities         = var.compute_workers ? jsonencode({ default = ["gcp:${google_service_account.compute[0].email}"] }) : ""
      tables_bucket_zone_root = "gs://${google_storage_bucket.tables.name}"
      tables_bucket_name      = google_storage_bucket.tables.name
      console_url             = var.console_url
      license_secret          = google_secret_manager_secret.license.secret_id
      admin_pw_secret         = google_secret_manager_secret.admin_pw.secret_id
      engineer_pw_secret      = google_secret_manager_secret.engineer_pw.secret_id
      db_url_secret           = google_secret_manager_secret.db_url.secret_id
      secret_store_key_secret = google_secret_manager_secret.secret_store_key.secret_id
      catalog_iam             = local.catalog_iam
      iam_db_user             = local.iam_db_user
      db_host                 = google_sql_database_instance.this.public_ip_address
      db_admin_pw_secret      = local.catalog_iam ? google_secret_manager_secret.db_admin_pw[0].secret_id : ""
      psql_image              = local.psql_image
      smtp_configured         = local.smtp_configured
      smtp_pw_secret          = local.smtp_configured ? google_secret_manager_secret.smtp_pw[0].secret_id : ""
      smtp_host               = var.smtp_host
      smtp_port               = var.smtp_port
      smtp_username           = var.smtp_username
      mail_from               = var.mail_from != "" ? var.mail_from : var.smtp_username
      mail_from_name          = var.mail_from_name
      smtp_starttls           = var.smtp_starttls
      sso_google_configured   = local.google_sso_configured
      sso_google_client_id    = var.sso_google_client_id
      sso_google_secret_ref   = local.google_sso_has_secret ? google_secret_manager_secret.sso_google_secret[0].secret_id : ""
      sso_google_domains      = join(",", var.sso_google_hosted_domains)
      sso_google_default_role = var.sso_google_default_role
      sso_google_group_map    = var.sso_google_group_map
      registry_secret         = var.registry_credentials != null ? google_secret_manager_secret.registry[0].secret_id : ""
    })
  }

  depends_on = [
    google_secret_manager_secret_version.license,
    google_secret_manager_secret_version.admin_pw,
    google_secret_manager_secret_version.engineer_pw,
    google_secret_manager_secret_version.db_url,
    google_secret_manager_secret_version.secret_store_key,
    google_secret_manager_secret_iam_member.access,
    google_storage_bucket_iam_member.tables,
    google_project_iam_member.platform_artifact_reader,
    google_sql_user.this,
    google_sql_user.platform_iam,
    google_project_iam_member.platform_sql_instance_user,
    google_secret_manager_secret_version.db_admin_pw,
    google_sql_database.this,
  ]
}
