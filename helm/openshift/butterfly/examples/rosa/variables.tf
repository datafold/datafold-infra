variable "region" {
  description = "AWS region of the ROSA cluster."
  type        = string
}

variable "name" {
  description = "Name of the Helm release and prefix of the AWS resources."
  type        = string
  default     = "butterfly"
}

variable "namespace" {
  description = "Namespace (OpenShift project) to create and deploy into."
  type        = string
  default     = "butterfly"
}

variable "vpc_id" {
  description = "VPC of the ROSA cluster."
  type        = string
}

variable "private_subnet_ids" {
  description = "The cluster's private subnets, in at least two availability zones (an RDS subnet group needs two)."
  type        = list(string)

  validation {
    condition     = length(var.private_subnet_ids) >= 2
    error_message = "private_subnet_ids needs at least two subnets in different availability zones (an RDS subnet group requirement)."
  }
}

variable "db_instance_class" {
  description = "RDS instance class."
  type        = string
  default     = "db.t4g.medium"
}

variable "kubeconfig_path" {
  description = "Kubeconfig that `oc login` wrote."
  type        = string
  default     = "~/.kube/config"
}

variable "kube_context" {
  description = "Kubeconfig context of the cluster; null uses the current context."
  type        = string
  default     = null
}

variable "hostname" {
  description = "Hostname for the Route, under the router's domain so its default certificate covers it: butterfly.<domain>, where `oc get ingresses.config cluster -o jsonpath='{.spec.domain}'` prints the domain."
  type        = string
}

variable "cluster_network_cidr" {
  description = "The cluster network, which the router connects to the server from: `oc get network.config cluster -o jsonpath='{.spec.clusterNetwork[*].cidr}'`."
  type        = string
  default     = "10.128.0.0/14"
}

variable "repository" {
  description = "Registry path of the Butterfly image without a tag."
  type        = string
}

variable "image_tag" {
  description = "Butterfly build tag (<yyyymmdd-HHMMSS>-<sha10>)."
  type        = string
}

variable "registry_auth" {
  description = "A .dockerconfigjson document for the image's registry, or null when the cluster can pull it without one."
  type        = string
  default     = null
  sensitive   = true
}

variable "hardened_scc" {
  description = "Create an SCC stricter than restricted-v2 and run every pod under it (needs cluster-admin)."
  type        = bool
  default     = true
}

variable "cells" {
  description = "Agent cells (the chart's cells.enabled): the workers that run agent code run under the SCC of cells_mode, and the namespace enforces Pod Security `privileged` instead of `restricted`."
  type        = bool
  default     = true
}

variable "cells_mode" {
  description = "The chart's cells.mode: `nested-container` (OpenShift 4.20 or newer) or `custom-scc`, for which this configuration creates the SCC in the chart's scc/butterfly-cells.yaml (OpenShift 4.19 and older)."
  type        = string
  default     = "nested-container"

  validation {
    condition     = contains(["nested-container", "custom-scc"], var.cells_mode)
    error_message = "cells_mode is nested-container or custom-scc."
  }
}

variable "psql_image" {
  description = "Image with psql for the database preparation Job."
  type        = string
  default     = "docker.io/library/postgres:17-alpine"
}

variable "install_chart" {
  description = "Install the chart. false keeps the database, the namespace and the secrets, and uninstalls Butterfly."
  type        = bool
  default     = true
}
