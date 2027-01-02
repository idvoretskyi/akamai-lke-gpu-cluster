output "kubectl_context" {
  description = "The kubectl context name for this cluster"
  value       = "lke${linode_lke_cluster.gpu_cluster.id}-ctx"
}

output "next_steps" {
  description = "How to use the cluster"
  value       = <<-EOT
    Context:  lke${linode_lke_cluster.gpu_cluster.id}-ctx  (kubectl config use-context ...)

    The model (${local.inference_service}) is deployed by Argo CD from ${var.gitops_repo_url}
    (${local.gitops_path} @ ${var.gitops_target_revision}). Its first start pulls ~7 GB of
    image and ~18 GB of weights from Hugging Face, which can take over an hour.

    From this directory (tofu/):
    ../scripts/status.sh          # is everything healthy?
    ../scripts/chat.sh "Hello"    # ask the model a question
    ../scripts/ui.sh argocd       # Argo CD UI on http://localhost:8081 (prints the password)
    ../scripts/ui.sh grafana      # Grafana on http://localhost:3000 (user admin)
    ../scripts/ui.sh prometheus   # Prometheus on http://localhost:9090
    ../scripts/gpu-test.sh        # raw nvidia-smi; needs the GPU free (see docs/operations.md)
  EOT
}
