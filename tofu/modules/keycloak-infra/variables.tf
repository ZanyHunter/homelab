variable "postgres_version" {
  description = "Pinned postgres:<version>-alpine image tag for Keycloak's hand-rolled backing database. Major version only (e.g. \"16\")."
  type        = string
}

variable "chart_versions" {
  type = object({
    keycloak = string
  })
}

variable "keycloak_version" {
  description = "Keycloak server image tag (quay.io/keycloak/keycloak), overriding the chart's own appVersion default. Keycloak never supports downgrading across minor versions (database schema changes), so raise it deliberately after a verified backup."
  type        = string
}

variable "nfs_storage_class_name" {
  type        = string
  description = "Name of the NFS StorageClass (core-addons unit's output) Postgres's data volume is provisioned on."
}

variable "ceph_storage_class_name" {
  type        = string
  description = "Name of the Ceph-backed StorageClass (core-addons unit's output) Postgres's data volume is provisioned on (#28) — real block storage, not NFS, for correct fsync/locking semantics."
}

variable "domain_name" {
  type        = string
  description = "Domain suffix for this environment (e.g. dev.thepugh.family) — drives Keycloak's own ingress hostname/frontend URL. See tofu/modules/network/variables.tf's domain_name for the full picture."
}
