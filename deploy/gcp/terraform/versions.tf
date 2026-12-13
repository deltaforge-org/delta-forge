# DeltaForge on GCP - provider and version pinning.
terraform {
  required_version = ">= 1.5.0"
  required_providers {
    google = {
      source  = "hashicorp/google"
      # 6.50 is the release this layout was validated with (the Cloud Run worker
      # pool resource with Direct VPC egress).
      version = ">= 6.50, < 7.0"
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.5"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
  zone    = var.zone
}
