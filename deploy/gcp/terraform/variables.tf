# DeltaForge on GCP - input variables. This file IS the deployment interface
# (the GCP analogue of deploy/azure/main.bicep parameters).

variable "project_id" {
  type        = string
  description = "GCP project ID to deploy into."
}

variable "region" {
  type        = string
  default     = "europe-west1"
  description = "GCP region."
}

variable "zone" {
  type        = string
  default     = "europe-west1-b"
  description = "GCP zone for the VM and its persistent disk."
}

variable "name_prefix" {
  type        = string
  default     = "deltaforge"
  description = "Short prefix for resource names (lowercase letters, digits, hyphens)."
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,18}$", var.name_prefix))
    error_message = "name_prefix must be 2-19 chars: lowercase letter first, then letters/digits/hyphens."
  }
}

variable "image" {
  type        = string
  default     = "ghcr.io/deltaforge-org/deltaforge-server:latest"
  description = "DeltaForge Platform container image (Artifact Registry, ghcr.io, or any registry)."
}

variable "registry_credentials" {
  type = object({
    server   = string
    username = string
    password = string
  })
  default     = null
  sensitive   = true
  description = "Optional Docker registry login for a private image. null for public images / Artifact Registry reachable by the VM service account."
}

variable "compute_image" {
  type        = string
  default     = "ghcr.io/deltaforge-org/deltaforge-compute:latest"
  description = "DeltaForge Compute node container image every worker runs. Artifact Registry / ghcr / any registry the compute service account can pull."
}

variable "compute_workers" {
  type        = bool
  default     = true
  description = "true (default): the default pool's workers run as a Cloud Run worker pool that delta-forge-scaler holds at the published target (compute-workers.tf). false: the platform VM keeps its own workers, started by its local applier (a single machine)."
}

variable "compute_min_nodes" {
  type        = number
  default     = 1
  description = "Workers kept while nothing asks for more (the default pool's minimum)."
  validation {
    condition     = var.compute_min_nodes >= 0
    error_message = "compute_min_nodes must be 0 or more."
  }
}

variable "compute_max_nodes" {
  type        = number
  default     = 2
  description = "Most workers (the default pool's maximum). Keep it within the license's node ceiling."
  validation {
    condition     = var.compute_max_nodes >= 1 && var.compute_max_nodes <= 64
    error_message = "compute_max_nodes must be between 1 and 64."
  }
}

variable "compute_cpu" {
  type        = string
  default     = "2"
  description = "vCPU per worker instance: 1, 2, 4, 6 or 8."
  validation {
    condition     = contains(["1", "2", "4", "6", "8"], var.compute_cpu)
    error_message = "compute_cpu must be 1, 2, 4, 6 or 8."
  }
}

variable "compute_memory" {
  type        = string
  default     = "4Gi"
  description = "Memory per worker instance (e.g. 4Gi); must suit compute_cpu."
}

variable "compute_spill_max_bytes" {
  type        = number
  default     = 1073741824
  description = "Most bytes the queries of one worker may spill together (DELTA_FORGE_SPILL_MAX_BYTES). A Cloud Run instance has no disk: its file system is held in the instance's memory, so spill uses the same memory the queries do. The default, 1 GiB, suits the default 4Gi; raise it only with compute_memory, because an instance past its memory is stopped and every query on it ends."
  validation {
    condition     = var.compute_spill_max_bytes > 0
    error_message = "compute_spill_max_bytes must be a positive byte count."
  }
}

variable "scaler_image" {
  type        = string
  default     = "ghcr.io/deltaforge-org/deltaforge-scaler:latest"
  description = "delta-forge-scaler image, which sets the worker pool's instance count to the published target."
}

variable "scale_target_token" {
  type        = string
  default     = ""
  sensitive   = true
  description = "A personal access token whose one scope is fleet:scale-target (an administrator: POST /api/v1/account/tokens with \"scopes\": [\"fleet:scale-target\"]). It can only be made once the control plane is up: leave it empty on the first apply, then apply again with it. Empty runs no scaler, and the workers keep compute_min_nodes."
}

variable "license_key" {
  type        = string
  sensitive   = true
  default     = ""
  description = "DeltaForge license key. Leave empty to auto-provision a Community license on first boot: the VM presents its Google-signed instance identity to the DeltaForge console (project-attested), so no pre-obtained key is needed. Set a key only to pin a purchased/higher tier."
}

variable "console_url" {
  type        = string
  default     = "https://console.deltaforge.org"
  description = "DeltaForge console (license service) base URL used for project-attested auto-provisioning when license_key is empty."
}

variable "admin_email" {
  type        = string
  default     = "admin@deltaforge.local"
  description = "Seeded admin account email."
}

variable "engineer_email" {
  type        = string
  default     = "engineer@deltaforge.local"
  description = "Seeded engineer account email."
}

variable "admin_password" {
  type        = string
  default     = ""
  sensitive   = true
  description = "Admin password. Empty to auto-generate (stored in Secret Manager)."
}

variable "engineer_password" {
  type        = string
  default     = ""
  sensitive   = true
  description = "Engineer password. Empty to auto-generate (stored in Secret Manager)."
}

variable "machine_type" {
  type        = string
  default     = "e2-standard-4"
  description = "Compute Engine machine type for the Platform VM (4 vCPU / 16 GB default)."
}

variable "data_disk_gb" {
  type        = number
  default     = 100
  description = "Persistent disk size (GiB) for /data (config + git workspace clones + engine state)."
}

variable "db_tier" {
  type        = string
  default     = "db-custom-1-3840"
  description = "Cloud SQL machine tier (1 vCPU / 3.75 GB default)."
}

variable "db_disk_gb" {
  type        = number
  default     = 32
  description = "Cloud SQL storage (GiB)."
}

variable "db_version" {
  type        = string
  default     = "POSTGRES_16"
  description = "Cloud SQL PostgreSQL version."
  validation {
    condition     = can(regex("^POSTGRES_[0-9]+$", var.db_version))
    error_message = "db_version is POSTGRES_<major>, for example POSTGRES_16."
  }
}

variable "catalog_auth" {
  type        = string
  default     = "password"
  description = "How the control plane signs in to the catalog database (plan 6b.6). password: the dfadmin URL from Secret Manager. iam: Cloud SQL IAM database authentication with the platform service account (no password in the URL). iam is for a NEW deployment only: an existing deployment's catalog tables belong to dfadmin, and the startup script stops before the platform starts rather than run a control plane that cannot read them."
  validation {
    condition     = contains(["password", "iam"], var.catalog_auth)
    error_message = "catalog_auth is password or iam."
  }
}

variable "enable_https" {
  type        = bool
  default     = true
  description = "Front the console/API with a Caddy sidecar terminating HTTPS. true for cloud; false exposes plain HTTP (console 3031, control plane 3000)."
}

variable "custom_domain" {
  type        = string
  default     = ""
  description = "Custom domain for a trusted Let's Encrypt certificate. Point its DNS A record at the static IP after first apply. Empty = use the static IP with Caddy's internal cert (browser warning; curl -k)."
}

variable "caddy_image" {
  type        = string
  default     = "caddy:2.8-alpine"
  description = "Caddy image for the TLS sidecar."
}

# ---- Optional SMTP mailer (mirrors the Bicep smtp* params) ----
variable "smtp_host" {
  type        = string
  default     = ""
  description = "SMTP server host. Empty skips mailer configuration (mail is logged)."
}
variable "smtp_port" {
  type        = number
  default     = 587
  description = "SMTP port."
}
variable "smtp_username" {
  type        = string
  default     = ""
  description = "SMTP username."
}
variable "smtp_password" {
  type        = string
  default     = ""
  sensitive   = true
  description = "SMTP password."
}
variable "mail_from" {
  type        = string
  default     = ""
  description = "From address for outbound mail (defaults to smtp_username if empty)."
}
variable "mail_from_name" {
  type        = string
  default     = "DeltaForge"
  description = "From display name for outbound mail."
}
variable "smtp_starttls" {
  type        = bool
  default     = true
  description = "Use STARTTLS for SMTP."
}

# ---- Optional single sign-on with Google Workspace (mirrors the Bicep
# entraSso* params on Azure and the SsoCognito* params on AWS). Leaving
# sso_google_client_id empty deploys the password-only login this module
# always produced. Register the OAuth client with authorized redirect URI:
#   {public_url}/api/v1/auth/sso/callback
variable "sso_google_client_id" {
  type        = string
  default     = ""
  description = "Google OAuth client id for DeltaForge sign-in. Empty disables SSO."
}
variable "sso_google_client_secret" {
  type        = string
  default     = ""
  sensitive   = true
  description = "Google OAuth client secret. Optional for a PKCE-only public client."
}
variable "sso_google_hosted_domains" {
  type        = list(string)
  default     = []
  description = <<-EOT
    Workspace domains (the `hd` claim) allowed to sign in, e.g. ["example.com"].
    Strongly recommended: an empty list admits any Google account on the
    internet to ATTEMPT sign-in (role mapping still gates what they get).
  EOT
}
variable "sso_google_default_role" {
  type        = string
  default     = "DATA_ANALYST"
  description = "Role a first-time SSO user receives when no group mapping matches."
}
variable "sso_google_group_map" {
  type        = string
  default     = ""
  description = "Claim-to-role rules, e.g. 'hd/equals:example.com => DATA_ENGINEER; * => DATA_ANALYST'."
}
