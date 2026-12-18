# ─── Cluster ──────────────────────────────────────────────────────────────────

output "cluster_id" {
  description = "The ID of the LKE cluster"
  value       = linode_lke_cluster.gpu_cluster.id
}

output "cluster_label" {
  description = "The label of the LKE cluster"
  value       = linode_lke_cluster.gpu_cluster.label
}

output "cluster_region" {
  description = "The region where the cluster is deployed"
  value       = linode_lke_cluster.gpu_cluster.region
}

output "kubernetes_version" {
  description = "The Kubernetes version running on the cluster"
  value       = linode_lke_cluster.gpu_cluster.k8s_version
}

output "api_endpoints" {
  description = "The API endpoints for the cluster"
  value       = linode_lke_cluster.gpu_cluster.api_endpoints
}

output "kubectl_context" {
  description = "The kubectl context name for this cluster"
  value       = "lke${linode_lke_cluster.gpu_cluster.id}-ctx"
}

output "cluster_dashboard_url" {
  description = "URL to the Linode cluster dashboard"
  value       = linode_lke_cluster.gpu_cluster.dashboard_url
}

# ─── Node Pools ───────────────────────────────────────────────────────────────
# Matched by instance type (see locals.tf).

output "gpu_node_pool_id" {
  description = "The ID of the GPU node pool (null when gpu_enabled = false)"
  value       = try(local.gpu_pool.id, null)
}

output "gpu_node_pool_count" {
  description = "Number of nodes in the GPU pool (null when gpu_enabled = false)"
  value       = try(local.gpu_pool.count, null)
}

output "system_node_pool_id" {
  description = "The ID of the dedicated system node pool"
  value       = local.system_pool.id
}

output "system_node_pool_count" {
  description = "Number of nodes in the system pool"
  value       = local.system_pool.count
}

# ─── Networking ───────────────────────────────────────────────────────────────

output "firewall_id" {
  description = "The ID of the firewall protecting the cluster"
  value       = linode_firewall.lke_firewall.id
}

# ─── Kubeconfig ──────────────────────────────────────────────────────────────

output "kubeconfig_path" {
  description = "Path to the merged kubeconfig file (when merge_kubeconfig = true)"
  value       = var.merge_kubeconfig ? "~/.kube/config (merged)" : "kubeconfig merge disabled — manage kubeconfig externally"
}

# ─── What to do next ──────────────────────────────────────────────────────────

output "next_steps" {
  description = "How to use the cluster"
  value       = <<-EOT
    Context:  lke${linode_lke_cluster.gpu_cluster.id}-ctx  (kubectl config use-context ...)

    The model (${local.inference_service}) is deployed by Argo CD from ${var.gitops_repo_url}
    (${local.gitops_path} @ ${var.gitops_target_revision}). Its first start pulls ~7 GB of
    image and ~32 GB of weights from Hugging Face, which can take over an hour.

    From this directory (tofu/):
    ../scripts/status.sh          # is everything healthy?
    ../scripts/chat.sh "Hello"    # ask the model a question
    ../scripts/ui.sh argocd       # Argo CD UI on http://localhost:8081 (prints the password)
    ../scripts/ui.sh grafana      # Grafana on http://localhost:3000 (user admin)
    ../scripts/ui.sh prometheus   # Prometheus on http://localhost:9090
    kubectl get ingress -n vllm   # tailnet address (when Tailscale is configured)
    ../scripts/gpu-test.sh        # raw nvidia-smi; needs the GPU free (see README)
  EOT
}

# ─── Secrets ─────────────────────────────────────────────────────────────────

output "grafana_admin_password" {
  description = "Grafana admin password"
  sensitive   = true
  value       = var.grafana_admin_password
}
