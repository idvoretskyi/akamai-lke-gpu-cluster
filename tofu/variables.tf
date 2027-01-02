# The few settings people actually change. Everything else (chart versions,
# CIDRs, sizes, tags) is an opinionated default in locals.tf.
#
# Put your values in tofu/tofu.auto.tfvars (copy tofu.auto.tfvars.example):
# OpenTofu loads *.auto.tfvars automatically, so a plain `tofu apply` works.

# ─── Cluster ──────────────────────────────────────────────────────────────────

variable "cluster_name_prefix" {
  description = "Prefix for the LKE cluster name (defaults to your system username when empty)"
  type        = string
  default     = ""
}

variable "region" {
  description = "Linode region. RTX 4000 Ada GPU plans (g2-gpu-*) are only offered in some regions; de-fra-2 (Frankfurt) and fr-par (Paris) are the EU ones."
  type        = string
  default     = "de-fra-2"

  validation {
    condition     = can(regex("^[a-z]{2,3}-[a-z]{2,10}[0-9]?(-[0-9]+)?$", var.region))
    error_message = "Region must match the Linode slug format (e.g. 'us-ord', 'eu-west', 'de-fra-2')."
  }
}

variable "kubernetes_version" {
  description = "Kubernetes version for the LKE cluster (format: 'X.Y'). LKE retires old versions, so bump this when it does."
  type        = string
  default     = "1.36"

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+$", var.kubernetes_version))
    error_message = "kubernetes_version must be in the format 'X.Y' (e.g. '1.36')."
  }
}

variable "merge_kubeconfig" {
  description = "Merge the cluster's kubeconfig into ~/.kube/config after apply (needs kubectl). Set false in CI or when you manage kubeconfig yourself."
  type        = bool
  default     = true
}

# ─── Nodes ────────────────────────────────────────────────────────────────────
# Both pools are fixed-size (no autoscaling), so cost is predictable.

variable "gpu_node_type" {
  description = "GPU node type. The default has one RTX 4000 Ada (20 GB VRAM) and 16 GB host RAM."
  type        = string
  default     = "g2-gpu-rtx4000a1-s"
  # List GPU plans: linode-cli linodes types --json | jq '.[] | select(.class=="gpu")'
}

variable "gpu_enabled" {
  description = "Whether the GPU pool exists; the model stays Pending when it is disabled."
  type        = bool
  default     = true
}

variable "gpu_node_count" {
  description = "Number of GPU nodes. The model server takes a whole GPU, so extra GPU pods need another node."
  type        = number
  default     = 1

  validation {
    condition     = var.gpu_node_count >= 1 && floor(var.gpu_node_count) == var.gpu_node_count
    error_message = "gpu_node_count must be a positive whole number."
  }
}

variable "system_node_type" {
  description = "System node type. The platform needs at least the 8 GB RAM of g6-standard-4."
  type        = string
  default     = "g6-standard-4"

  validation {
    condition     = var.system_node_type != var.gpu_node_type
    error_message = "system_node_type must differ from gpu_node_type so the two pools remain distinguishable by instance type."
  }
}

# ─── Access ───────────────────────────────────────────────────────────────────

variable "allowed_kubectl_ips" {
  description = "IPv4 CIDR ranges allowed to reach the Kubernetes API (LKE control plane ACL). Required: list every machine that runs tofu or kubectl."
  type        = list(string)

  validation {
    condition     = length(var.allowed_kubectl_ips) > 0 && alltrue([for ip in var.allowed_kubectl_ips : can(cidrnetmask(ip))])
    error_message = "allowed_kubectl_ips needs at least one entry, each a valid IPv4 CIDR (e.g. '203.0.113.10/32')."
  }
}

variable "gateway_service_type" {
  description = "Service type of the Envoy proxy behind the model Gateway. ClusterIP (default) keeps the unauthenticated model endpoint private. LoadBalancer exposes it publicly through a Linode NodeBalancer (~$10/month)."
  type        = string
  default     = "ClusterIP"

  validation {
    condition     = contains(["ClusterIP", "LoadBalancer"], var.gateway_service_type)
    error_message = "gateway_service_type must be ClusterIP or LoadBalancer."
  }
}

variable "grafana_admin_password" {
  description = "Admin password for Grafana (reached with kubectl port-forward). Required. Only used when Grafana's volume is first created (see docs/operations.md)."
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.grafana_admin_password) >= 12
    error_message = "grafana_admin_password must have at least 12 characters."
  }
}

# ─── GitOps ───────────────────────────────────────────────────────────────────

variable "gitops_repo_url" {
  description = "Git repository Argo CD syncs the model from. Must be readable without credentials (a public repo or fork)."
  type        = string
  default     = "https://github.com/idvoretskyi/akamai-lke-gpu-cluster.git"
}

variable "gitops_target_revision" {
  description = "Branch, tag or commit of gitops_repo_url to sync. Point it at a feature branch to try changes to gitops/ before merging."
  type        = string
  default     = "main"
}

# ─── Storage ──────────────────────────────────────────────────────────────────

variable "model_s3_access_key" {
  description = "Access key of a read-only Object Storage key for the bucket that holds the model weights (optional: only for an s3:// storageUri, e.g. a private model mirror). Leave empty to skip the Secret; the default model is pulled from Hugging Face."
  type        = string
  default     = ""
  sensitive   = true
}

variable "model_s3_secret_key" {
  description = "Secret key matching model_s3_access_key."
  type        = string
  default     = ""
  sensitive   = true
}

variable "monitoring_storage_class" {
  description = "Monitoring StorageClass. Retained volumes continue billing; PVC storage classes are immutable."
  type        = string
  default     = "linode-block-storage"

  validation {
    condition     = contains(["linode-block-storage", "linode-block-storage-retain"], var.monitoring_storage_class)
    error_message = "monitoring_storage_class must be linode-block-storage or linode-block-storage-retain."
  }
}
