# MinIO: an S3-compatible gateway in front of the NFS share, since Velero
# needs an S3 API and doesn't speak NFS natively. Single-tenant standalone
# mode is plenty for homelab scale; its own data volume is just another PVC
# on the existing nfs_storage-backed StorageClass.
resource "kubernetes_namespace" "minio" {
  metadata {
    name = "minio"
    labels = {
      # The main minio Deployment itself passes "restricted" cleanly with the
      # explicit containerSecurityContext below, but the chart's post-install
      # Job (makeBucketJob/makeUserJob, creates the bucket/root user) has its
      # own separate securityContext value that only exposes {enabled,
      # runAsUser, runAsGroup} — no way to set the allowPrivilegeEscalation/
      # capabilities/seccompProfile "restricted" also requires. PSA applies
      # namespace-wide, so the whole namespace stays at "baseline" (still a
      # real improvement over the previous unrestricted default) rather than
      # patching around the chart's limited values schema for a Job that
      # only runs once at install/upgrade time.
      "pod-security.kubernetes.io/enforce" = "baseline"
      "pod-security.kubernetes.io/audit"   = "baseline"
      "pod-security.kubernetes.io/warn"    = "baseline"
    }
  }
}

resource "random_password" "minio_root_password" {
  length  = 32
  special = false
}

resource "kubernetes_secret" "minio_credentials" {
  metadata {
    name      = "minio-credentials"
    namespace = kubernetes_namespace.minio.metadata[0].name
  }

  data = {
    rootUser     = "velero-admin"
    rootPassword = random_password.minio_root_password.result
  }

  type = "Opaque"
}

resource "helm_release" "minio" {
  name       = "minio"
  repository = "https://charts.min.io/"
  chart      = "minio"
  version    = var.chart_versions.minio
  namespace  = kubernetes_namespace.minio.metadata[0].name

  values = [
    yamlencode({
      mode           = "standalone"
      existingSecret = kubernetes_secret.minio_credentials.metadata[0].name
      persistence = {
        enabled      = true
        storageClass = var.nfs_storage_class_name
        size         = var.backup.minio_storage_size
      }
      # Chart default is a 16Gi memory *request* (sized for distributed mode)
      # — wildly oversized for a single-tenant backup target.
      resources = {
        requests = {
          memory = "512Mi"
        }
      }
      containerSecurityContext = {
        allowPrivilegeEscalation = false
        capabilities             = { drop = ["ALL"] }
        runAsNonRoot             = true
        seccompProfile           = { type = "RuntimeDefault" }
      }
      buckets = [
        {
          name   = var.backup.minio_bucket
          policy = "none"
          purge  = false
        }
      ]
      # No ingress/LoadBalancer: internal-only, reached in-cluster by Velero
      # over ClusterIP (the chart default).
    })
  ]

  depends_on = [
    kubernetes_secret.minio_credentials,
  ]
}

# Velero: backs up Kubernetes object definitions (Deployments, Services,
# ConfigMaps/Secrets, PVC/PV objects, ArgoCD Applications, etc.) to the MinIO
# bucket above. File-system backup (restic/kopia, deployNodeAgent) and CSI
# volume snapshots are both left disabled: today everything is already
# NFS-backed, and that NFS share has its own offsite backup outside this
# repo's concern — backing up the same bytes a second way through Velero
# would be redundant. Revisit if a non-NFS-backed volume type shows up.
resource "kubernetes_namespace" "velero" {
  metadata {
    name = "velero"
    labels = {
      # The main Deployment (+ its velero-plugin-for-aws initContainer) and
      # the chart's pre-upgrade "velero-upgrade-crds" hook Job would only need
      # "baseline" (see the securityContext comments below for the hook Job's
      # own gap) — but node-agent's DaemonSet (File System Backup, #28's
      # follow-up: actual volume data, not just object definitions) genuinely
      # needs host-level access to every pod's volume mount path
      # (nodeAgent.podVolumePath, /var/lib/kubelet/pods) and runs as root by
      # the chart's own default (nodeAgent.podSecurityContext.runAsUser: 0) —
      # same category of need as metallb-system/csi-driver-nfs/monitoring/
      # ceph-csi-rbd's node-level DaemonSets.
      "pod-security.kubernetes.io/enforce" = "privileged"
      "pod-security.kubernetes.io/audit"   = "privileged"
      "pod-security.kubernetes.io/warn"    = "privileged"
    }
  }
}

locals {
  velero_container_security_context = {
    allowPrivilegeEscalation = false
    capabilities             = { drop = ["ALL"] }
    runAsNonRoot             = true
    # Required alongside runAsNonRoot: the velero image's default user is a
    # non-numeric name ("cnb", a Cloud Native Buildpacks convention), and the
    # kubelet can't verify a non-numeric user is actually non-root without an
    # explicit numeric runAsUser — found live as a CreateContainerConfigError
    # on the chart's velero-upgrade-crds pre-upgrade hook Job.
    runAsUser      = 1000
    seccompProfile = { type = "RuntimeDefault" }
  }
}

resource "kubernetes_secret" "velero_minio_credentials" {
  metadata {
    name      = "velero-minio-credentials"
    namespace = kubernetes_namespace.velero.metadata[0].name
  }

  # velero-plugin-for-aws expects a single "cloud" key holding an AWS-style
  # credentials file — MinIO reuses its S3-compatible API for this.
  data = {
    cloud = <<-EOT
      [default]
      aws_access_key_id=velero-admin
      aws_secret_access_key=${random_password.minio_root_password.result}
    EOT
  }

  type = "Opaque"
}

resource "helm_release" "velero" {
  name       = "velero"
  repository = "https://velero-io.github.io/helm-chart/"
  chart      = "velero"
  version    = var.chart_versions.velero
  namespace  = kubernetes_namespace.velero.metadata[0].name

  values = [
    yamlencode({
      # The chart's default appVersion trails the Velero patch releases that
      # fix the stuck backup queue; mise.toml's velero CLI pin must match.
      image = {
        tag = "v${var.velero_version}"
      }
      initContainers = [
        {
          name  = "velero-plugin-for-aws"
          image = "velero/velero-plugin-for-aws:v${var.velero_plugin_for_aws_version}"
          volumeMounts = [
            { name = "plugins", mountPath = "/target" }
          ]
          securityContext = local.velero_container_security_context
        }
      ]
      containerSecurityContext = local.velero_container_security_context
      credentials = {
        useSecret      = true
        existingSecret = kubernetes_secret.velero_minio_credentials.metadata[0].name
      }
      snapshotsEnabled = false
      # File System Backup (kopia/restic) — actual volume *data*, not just
      # Kubernetes object definitions, needed now that Ceph-backed PVCs exist
      # (#28) and aren't otherwise covered by anything (Ceph's own
      # replication protects against disk failure, not accidental/logical
      # data loss; the NAS's offsite backup only ever covered NFS-backed
      # data). Opt-in per-pod via the backup.velero.io/backup-volumes
      # annotation (see keycloak-infra's Postgres StatefulSet) rather than
      # defaultVolumesToFsBackup — deliberately not backing up every volume
      # in the cluster (MinIO's own data, Loki chunks, Prometheus TSDB, etc.)
      # by default, consistent with this repo's preference for explicit
      # opt-in over broad defaults. Works identically regardless of which
      # StorageClass a PVC uses, so it's one mechanism for both NFS- and
      # Ceph-backed volumes rather than needing CSI snapshots as a second,
      # Ceph-only mechanism.
      deployNodeAgent = true
      configuration = {
        # File System Backup's kopia repository writes its config under
        # $HOME/udmrepo — with runAsUser=1000 and no matching /etc/passwd
        # entry in the image, $HOME is unset, so kopia resolves that to the
        # filesystem root and fails with "mkdir /udmrepo: permission denied".
        # Found live on the very first real backup attempt after enabling
        # File System Backup. /tmp is writable regardless of the container's
        # non-root securityContext.
        extraEnvVars = [
          { name = "HOME", value = "/tmp" }
        ]
        # Garage is the backend now (#108). The location keeps its original
        # name "default" on purpose: every existing kopia BackupRepository is
        # keyed off it (<namespace>-default-kopia), so renaming it would
        # orphan all of them. MinIO (still deployed, no longer referenced
        # here) is retired separately once its history is copied and soaked.
        backupStorageLocation = [
          {
            name     = "default"
            provider = "aws"
            bucket   = var.garage.bucket
            default  = true
            credential = {
              name = kubernetes_secret.velero_garage_credentials.metadata[0].name
              key  = "cloud"
            }
            config = {
              # Garage validates the region against its s3_region setting.
              region           = "garage"
              s3Url            = "http://garage.${kubernetes_namespace.garage.metadata[0].name}.svc.cluster.local:3900"
              s3ForcePathStyle = "true"
            }
          }
        ]
      }
      schedules = {
        cluster-daily = {
          schedule = var.backup.schedule
          template = {
            ttl = var.backup.ttl
          }
        }
      }
    })
  ]

  depends_on = [
    kubernetes_deployment_v1.garage,
    kubernetes_secret.velero_garage_credentials,
  ]
}

# --- NetworkPolicies: default-deny + only the traffic each namespace
# actually needs (#31) ---------------------------------------------------
locals {
  backup_namespaces = {
    minio  = kubernetes_namespace.minio.metadata[0].name
    garage = kubernetes_namespace.garage.metadata[0].name
    velero = kubernetes_namespace.velero.metadata[0].name
  }
}

resource "kubernetes_network_policy" "default_deny_all" {
  for_each = local.backup_namespaces

  metadata {
    name      = "default-deny-all"
    namespace = each.value
  }

  spec {
    pod_selector {}
    policy_types = ["Ingress", "Egress"]
  }
}

resource "kubernetes_network_policy" "allow_dns_egress" {
  for_each = local.backup_namespaces

  metadata {
    name      = "allow-dns-egress"
    namespace = each.value
  }

  spec {
    pod_selector {}
    policy_types = ["Egress"]

    egress {
      to {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "kube-system" }
        }
      }
      ports {
        port     = "53"
        protocol = "UDP"
      }
      ports {
        port     = "53"
        protocol = "TCP"
      }
    }
  }
}

# Same-namespace pod-to-pod traffic (e.g. minio's own post-install "make
# bucket" Job talking to the minio Deployment's Service) — found live that
# without this, that Job hangs forever with no obvious error, just a stuck
# 0/1 "Running" post-upgrade hook. Applied to every namespace by default
# rather than judged case-by-case per pod, since a helper Job/sidecar's
# same-namespace traffic need is easy to miss ahead of time.
resource "kubernetes_network_policy" "allow_same_namespace" {
  for_each = local.backup_namespaces

  metadata {
    name      = "allow-same-namespace"
    namespace = each.value
  }

  spec {
    pod_selector {}
    policy_types = ["Ingress", "Egress"]

    ingress {
      from {
        pod_selector {}
      }
    }
    egress {
      to {
        pod_selector {}
      }
    }
  }
}

# velero's controller and node-agent read/write Kubernetes objects directly.
# kube-proxy DNATs the kubernetes.default Service (10.96.0.1:443) to the
# control-plane node IPs on 6443 before a policy engine sees the packet, so
# node subnet:6443 is the rule that matters; the ClusterIP rule is kept for
# engines that evaluate before the DNAT.
resource "kubernetes_network_policy" "velero_allow_apiserver_egress" {
  metadata {
    name      = "allow-apiserver-egress"
    namespace = kubernetes_namespace.velero.metadata[0].name
  }

  spec {
    pod_selector {}
    policy_types = ["Egress"]

    egress {
      to {
        # The in-cluster kubernetes.default.svc ClusterIP is stable and has
        # no pod selector to match against, hence an ipBlock instead.
        ip_block {
          cidr = "10.96.0.1/32"
        }
      }
      ports {
        port     = "443"
        protocol = "TCP"
      }
    }
    egress {
      to {
        ip_block {
          cidr = var.network_cidr
        }
      }
      ports {
        port     = "6443"
        protocol = "TCP"
      }
    }
  }
}

# velero -> minio (backupStorageLocation), and the matching ingress side.
resource "kubernetes_network_policy" "velero_allow_minio_egress" {
  metadata {
    name      = "allow-minio-egress"
    namespace = kubernetes_namespace.velero.metadata[0].name
  }

  spec {
    pod_selector {}
    policy_types = ["Egress"]

    egress {
      to {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = kubernetes_namespace.minio.metadata[0].name }
        }
      }
      ports {
        port     = "9000"
        protocol = "TCP"
      }
    }
  }
}

resource "kubernetes_network_policy" "minio_allow_velero_ingress" {
  metadata {
    name      = "allow-velero-ingress"
    namespace = kubernetes_namespace.minio.metadata[0].name
  }

  spec {
    pod_selector {}
    policy_types = ["Ingress"]

    ingress {
      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = kubernetes_namespace.velero.metadata[0].name }
        }
      }
      ports {
        port     = "9000"
        protocol = "TCP"
      }
    }
  }
}

# Prometheus's additionalScrapeConfigs job (tofu/modules/observability)
# scrapes Velero's own metrics endpoint directly.
resource "kubernetes_network_policy" "velero_allow_monitoring_ingress" {
  metadata {
    name      = "allow-monitoring-ingress"
    namespace = kubernetes_namespace.velero.metadata[0].name
  }

  spec {
    pod_selector {}
    policy_types = ["Ingress"]

    ingress {
      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "monitoring" }
        }
      }
      ports {
        port     = "8085"
        protocol = "TCP"
      }
    }
  }
}
