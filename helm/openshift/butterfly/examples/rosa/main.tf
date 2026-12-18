# A test deployment of the chart on a ROSA (Red Hat OpenShift Service on AWS)
# cluster that already exists, with RDS for PostgreSQL in the cluster's VPC.
#
# It is for trying the chart on a real OpenShift cluster, not for production:
# the database has no deletion protection and no final snapshot, and the
# encryption key is not protected against `terraform destroy`. README.md has
# the run order.
#
# What it makes:
#   - RDS for PostgreSQL 17 in the cluster's private subnets: the master login
#     is not a superuser, like most managed PostgreSQL services.
#   - The namespace, with Pod Security Admission `restricted` enforced, or
#     `privileged` with cells (the chart's default), whose workers need an
#     unconfined seccomp profile (README → Cells).
#   - The Secret the chart reads, and an image pull Secret if you give one.
#   - With hardened_scc: an SCC stricter than restricted-v2 (no added
#     capabilities at all), which the chart is then told to use.
#   - With cells_mode = "custom-scc": the cells SCC from the chart's
#     scc/butterfly-cells.yaml, as a cluster administrator would create it.
#   - A one-off Job that prepares the database login (below).
#   - With install_chart: the chart itself, from ../.. (the chart directory).

terraform {
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.16, < 7.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = ">= 2.38, < 3.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = ">= 3.0, < 4.0"
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.6, < 4.0"
    }
  }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project   = "butterfly"
      Terraform = "true"
    }
  }
}

# `oc login` first; the providers use the kubeconfig it writes.
provider "kubernetes" {
  config_path    = var.kubeconfig_path
  config_context = var.kube_context
}

provider "helm" {
  kubernetes = {
    config_path    = var.kubeconfig_path
    config_context = var.kube_context
  }
}

locals {
  scc_name = var.hardened_scc ? "${var.name}-hardened" : ""
  # The chart's resource prefix: the release name, or <release>-butterfly
  # when the release name does not contain "butterfly".
  fullname = strcontains(var.name, "butterfly") ? var.name : "${var.name}-butterfly"
}

# ---- database ----------------------------------------------------------------

data "aws_vpc" "cluster" {
  id = var.vpc_id
}

resource "random_password" "db" {
  length  = 32
  special = false # no percent-encoding in the URL
}

resource "random_password" "db_encryption_key" {
  length  = 64
  special = false
}

resource "random_password" "install_password" {
  length  = 32
  special = false
}

resource "aws_db_subnet_group" "this" {
  name       = var.name
  subnet_ids = var.private_subnet_ids
}

# The cluster's pods reach RDS from the nodes' addresses (OVN-Kubernetes
# SNATs egress to the node), so the VPC's CIDR is the source.
resource "aws_security_group" "db" {
  name        = "${var.name}-db"
  description = "PostgreSQL from the cluster VPC"
  vpc_id      = var.vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "db" {
  security_group_id = aws_security_group.db.id
  description       = "PostgreSQL from the VPC"
  cidr_ipv4         = data.aws_vpc.cluster.cidr_block
  from_port         = 5432
  to_port           = 5432
  ip_protocol       = "tcp"
}

resource "aws_db_parameter_group" "this" {
  name   = "${var.name}-pg17"
  family = "postgres17"

  parameter {
    name         = "max_connections"
    value        = "400"
    apply_method = "pending-reboot"
  }

  parameter {
    name         = "rds.force_ssl"
    value        = "1"
    apply_method = "pending-reboot"
  }
}

resource "aws_db_instance" "this" {
  identifier     = var.name
  engine         = "postgres"
  engine_version = "17"
  instance_class = var.db_instance_class

  allocated_storage = 50
  storage_type      = "gp3"
  storage_encrypted = true

  db_name  = "butterfly"
  username = "butterfly"
  password = random_password.db.result
  port     = 5432

  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.db.id]
  parameter_group_name   = aws_db_parameter_group.this.name
  publicly_accessible    = false
  multi_az               = false

  apply_immediately          = true
  auto_minor_version_upgrade = true
  backup_retention_period    = 1

  # A test database: destroy removes it without a snapshot.
  deletion_protection = false
  skip_final_snapshot = true
}

locals {
  database_url = "postgresql://butterfly:${random_password.db.result}@${aws_db_instance.this.address}:5432/butterfly?sslmode=require"
}

# ---- namespace and secrets ---------------------------------------------------

# Pod Security Admission `restricted`, enforced, with OpenShift's label
# synchronisation off so the labels stay as set here. With cells, enforce is
# `privileged`: the cell workers' seccomp profile is `Unconfined`, which
# `restricted` and `baseline` refuse; audit and warn stay `restricted`, so
# every exception shows.
resource "kubernetes_namespace_v1" "this" {
  metadata {
    name = var.namespace
    labels = {
      "pod-security.kubernetes.io/enforce"             = var.cells ? "privileged" : "restricted"
      "pod-security.kubernetes.io/audit"               = "restricted"
      "pod-security.kubernetes.io/warn"                = "restricted"
      "security.openshift.io/scc.podSecurityLabelSync" = "false"
    }
  }
}

resource "kubernetes_secret_v1" "butterfly" {
  metadata {
    name      = "butterfly"
    namespace = kubernetes_namespace_v1.this.metadata[0].name
  }

  data = {
    DATAFOLD_DATABASE_URL      = local.database_url
    DATAFOLD_DB_ENCRYPTION_KEY = random_password.db_encryption_key.result
    DATAFOLD_INSTALL_PASSWORD  = random_password.install_password.result
  }
}

resource "kubernetes_secret_v1" "pull" {
  count = var.registry_auth == null ? 0 : 1

  metadata {
    name      = "butterfly-pull"
    namespace = kubernetes_namespace_v1.this.metadata[0].name
  }

  type = "kubernetes.io/dockerconfigjson"

  data = {
    ".dockerconfigjson" = var.registry_auth
  }
}

# PostgreSQL 16+: a login that has CREATEROLE but is not a superuser (the RDS
# master, an Azure Flexible Server admin) must be given the roles it creates,
# or the first migration fails with `must be able to SET ROLE`. Any managed
# PostgreSQL needs this line once before the first install.
resource "kubernetes_job_v1" "prepare_database" {
  metadata {
    name      = "${var.name}-prepare-database"
    namespace = kubernetes_namespace_v1.this.metadata[0].name
  }

  spec {
    backoff_limit = 4

    template {
      metadata {}
      spec {
        restart_policy                  = "Never"
        automount_service_account_token = false

        security_context {
          run_as_non_root = true
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        container {
          name    = "psql"
          image   = var.psql_image
          command = ["sh", "-c", "psql \"$DATAFOLD_DATABASE_URL\" -v ON_ERROR_STOP=1 -c \"ALTER ROLE butterfly SET createrole_self_grant = 'set, inherit'\""]

          env {
            name = "DATAFOLD_DATABASE_URL"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.butterfly.metadata[0].name
                key  = "DATAFOLD_DATABASE_URL"
              }
            }
          }

          security_context {
            allow_privilege_escalation = false
            run_as_non_root            = true
            capabilities {
              drop = ["ALL"]
            }
          }
        }
      }
    }
  }

  wait_for_completion = true

  timeouts {
    create = "10m"
  }

  depends_on = [aws_db_instance.this]
}

# ---- a stricter SCC ----------------------------------------------------------

# restricted-v2 without NET_BIND_SERVICE: no capability can be added. Bound to
# nobody here; the chart grants its own ServiceAccounts `use` of it by name.
resource "kubernetes_manifest" "scc" {
  count = var.hardened_scc ? 1 : 0

  manifest = {
    apiVersion = "security.openshift.io/v1"
    kind       = "SecurityContextConstraints"
    metadata = {
      name = local.scc_name
    }
    allowHostDirVolumePlugin = false
    allowHostIPC             = false
    allowHostNetwork         = false
    allowHostPID             = false
    allowHostPorts           = false
    allowPrivilegeEscalation = false
    allowPrivilegedContainer = false
    allowedCapabilities      = []
    defaultAddCapabilities   = []
    requiredDropCapabilities = ["ALL"]
    readOnlyRootFilesystem   = false
    fsGroup                  = { type = "MustRunAs" }
    runAsUser                = { type = "MustRunAsRange" }
    seLinuxContext           = { type = "MustRunAs" }
    supplementalGroups       = { type = "RunAsAny" }
    seccompProfiles          = ["runtime/default"]
    users                    = []
    groups                   = []
    volumes                  = ["configMap", "csi", "downwardAPI", "emptyDir", "ephemeral", "persistentVolumeClaim", "projected", "secret"]
  }
}

# The SCC the chart ships for cells.mode custom-scc, unchanged. The chart
# grants its cells ServiceAccount `use` of it.
resource "kubernetes_manifest" "cells_scc" {
  count = var.cells && var.cells_mode == "custom-scc" ? 1 : 0

  manifest = yamldecode(file("${path.module}/../../scc/butterfly-cells.yaml"))
}

# ---- the chart ---------------------------------------------------------------

resource "helm_release" "butterfly" {
  count = var.install_chart ? 1 : 0

  name      = var.name
  namespace = kubernetes_namespace_v1.this.metadata[0].name
  chart     = "${path.module}/../.."

  # The migrate hook runs first and may take minutes on a new database.
  timeout = 1800
  wait    = true

  values = [yamlencode({
    image = {
      repository  = var.repository
      tag         = var.image_tag
      pullSecrets = var.registry_auth == null ? [] : [kubernetes_secret_v1.pull[0].metadata[0].name]
    }
    secrets = {
      existingSecret = kubernetes_secret_v1.butterfly.metadata[0].name
    }
    butterfly = {
      hostname          = var.hostname
      environment       = "test"
      forwardedAllowIps = var.cluster_network_cidr
      # Two 4 vCPU / 16 GiB workers leave Butterfly about 5 CPU and 14 GiB
      # after the platform's own pods. The requests are small enough that an
      # upgrade fits next to the running release: the migrate Job first, then
      # a second pod of every worker class and one more server pod (about
      # 2.75 CPU and 11 GiB at the peak). The limits, which the app sizes its
      # work from, stay higher; the nodes are overcommitted on memory.
      server = { instances = 2, cpu = "250m", memoryMiB = 4096, memoryRequestMiB = 1024 }
      workers = {
        scheduler   = { cpu = "250m", memoryMiB = 4096, memoryRequestMiB = 1024, scratch = { data = "10Gi", lib = "5Gi" } }
        diffs       = { cpu = "500m", memoryMiB = 8192, memoryRequestMiB = 2048, scratch = { data = "20Gi", lib = "5Gi" } }
        thunderbolt = { cpu = "250m", memoryMiB = 4096, memoryRequestMiB = 1024, scratch = { data = "10Gi", lib = "10Gi" } }
      }
      migrate = { cpu = "500m", memoryMiB = 2048, memoryRequestMiB = 1024 }
    }
    scc = {
      name = local.scc_name
    }
    cells = {
      enabled = var.cells
      mode    = var.cells_mode
    }
  })]

  depends_on = [kubernetes_manifest.scc, kubernetes_manifest.cells_scc, kubernetes_job_v1.prepare_database]
}
