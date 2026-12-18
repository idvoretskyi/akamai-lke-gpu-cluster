# The platform: every Helm release, in install order.
#
#   metrics_server ─> kube_prometheus_stack ─┬─> cert_manager ─┬─> hami ──────────┐
#                                            │                 └─> envoy_gateway ─┴─> kserve (+ llmisvc) ─> argo_cd Application
#                                            └─> argo_cd ─────────────────────────────────────────────────┘
#
# Everything except the GPU operands runs on the system pool (the values/*.yaml
# files pin it). The model itself is not here: Argo CD deploys it from
# gitops/vllm (see the argo_cd section at the bottom).
#
# Releases are atomic, so a failed install or upgrade rolls back instead of
# leaving a half-installed chart behind.

# ─── HAMi ─────────────────────────────────────────────────────────────────────
# CNCF GPU device plugin and scheduler extension: advertises nvidia.com/gpu,
# can share a card between pods, and exports GPU metrics (ServiceMonitors).
# LKE GPU nodes already ship the NVIDIA driver and container toolkit. Installed
# after cert-manager, which issues the certificate of HAMi's admission webhook.

resource "kubernetes_namespace_v1" "hami" {
  metadata {
    name   = "hami-system"
    labels = merge(local.namespace_labels, { "app.kubernetes.io/name" = "hami" })
  }
}

resource "helm_release" "hami" {
  name       = "hami"
  repository = "https://project-hami.github.io/HAMi/"
  chart      = "hami"
  version    = local.chart_versions.hami
  namespace  = kubernetes_namespace_v1.hami.metadata[0].name

  create_namespace = false
  wait             = true
  wait_for_jobs    = true
  atomic           = true
  cleanup_on_fail  = true
  max_history      = 5
  timeout          = local.helm_timeout

  values = [file("${path.module}/values/hami.yaml")]

  depends_on = [helm_release.cert_manager, helm_release.kube_prometheus_stack]
}

# ─── Metrics Server ───────────────────────────────────────────────────────────
# kubectl top, and the HPAs KServe creates.

resource "helm_release" "metrics_server" {
  name       = "metrics-server"
  repository = "https://kubernetes-sigs.github.io/metrics-server/"
  chart      = "metrics-server"
  version    = local.chart_versions.metrics_server
  namespace  = "kube-system" # already exists

  create_namespace = false
  wait             = true
  wait_for_jobs    = true
  atomic           = true
  cleanup_on_fail  = true
  max_history      = 5
  timeout          = local.helm_timeout

  values = [file("${path.module}/values/metrics-server.yaml")]
}

# ─── Prometheus + Grafana ─────────────────────────────────────────────────────
# Installed before the add-ons below so the ServiceMonitor CRD exists when
# cert-manager and Argo CD create their ServiceMonitors.

resource "kubernetes_namespace_v1" "monitoring" {
  metadata {
    name   = "monitoring"
    labels = merge(local.namespace_labels, { "app.kubernetes.io/name" = "kube-prometheus-stack" })
  }
}

resource "helm_release" "kube_prometheus_stack" {
  name       = "kube-prometheus-stack"
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "kube-prometheus-stack"
  version    = local.chart_versions.kube_prometheus_stack
  namespace  = kubernetes_namespace_v1.monitoring.metadata[0].name

  create_namespace = false
  wait             = true
  wait_for_jobs    = true
  atomic           = true
  cleanup_on_fail  = true
  max_history      = 5
  timeout          = 900

  values = [
    templatefile("${path.module}/values/kube-prometheus-stack.yaml.tftpl", {
      prometheus_retention    = local.prometheus_retention
      prometheus_storage_size = local.prometheus_storage_size
      grafana_storage_size    = local.grafana_storage_size
      # JSON string = valid YAML scalar, so any password survives intact.
      grafana_admin_password = jsonencode(var.grafana_admin_password)
      storage_class          = var.monitoring_storage_class
    })
  ]

  depends_on = [helm_release.metrics_server]
}

# ─── cert-manager ─────────────────────────────────────────────────────────────
# TLS certificates for KServe's admission webhooks.

resource "kubernetes_namespace_v1" "cert_manager" {
  metadata {
    name   = "cert-manager"
    labels = merge(local.namespace_labels, { "app.kubernetes.io/name" = "cert-manager" })
  }
}

resource "helm_release" "cert_manager" {
  name       = "cert-manager"
  repository = "https://charts.jetstack.io"
  chart      = "cert-manager"
  version    = local.chart_versions.cert_manager
  namespace  = kubernetes_namespace_v1.cert_manager.metadata[0].name

  create_namespace = false
  wait             = true
  wait_for_jobs    = true
  atomic           = true
  cleanup_on_fail  = true
  max_history      = 5
  timeout          = local.helm_timeout

  values = [file("${path.module}/values/cert-manager.yaml")]

  depends_on = [helm_release.kube_prometheus_stack]
}

# ─── Envoy Gateway ────────────────────────────────────────────────────────────
# Gateway API CRDs and implementation. Each Gateway gets an Envoy proxy whose
# Service is ClusterIP unless var.gateway_service_type says otherwise.

resource "kubernetes_namespace_v1" "envoy_gateway" {
  metadata {
    name   = "envoy-gateway-system"
    labels = merge(local.namespace_labels, { "app.kubernetes.io/name" = "envoy-gateway" })
  }
}

resource "helm_release" "envoy_gateway" {
  name       = "envoy-gateway"
  repository = "oci://docker.io/envoyproxy"
  chart      = "gateway-helm"
  version    = local.chart_versions.envoy_gateway
  namespace  = kubernetes_namespace_v1.envoy_gateway.metadata[0].name

  create_namespace = false
  wait             = true
  wait_for_jobs    = true
  atomic           = true
  cleanup_on_fail  = true
  max_history      = 5
  timeout          = local.helm_timeout

  values = [file("${path.module}/values/envoy-gateway.yaml")]

  depends_on = [helm_release.kube_prometheus_stack]
}

# The "envoy" GatewayClass and its EnvoyProxy settings. Custom resources whose
# CRDs come from the release above can't be planned with kubernetes_manifest on
# a fresh cluster, so they ship as a tiny local chart installed after it.
# KServe's chart hardcodes gatewayClassName: envoy, so the name is not a variable.
resource "helm_release" "gateway_class" {
  name      = "envoy-gateway-class"
  chart     = "${path.module}/charts/gateway-class"
  namespace = kubernetes_namespace_v1.envoy_gateway.metadata[0].name

  create_namespace = false
  wait             = true
  atomic           = true
  cleanup_on_fail  = true
  max_history      = 5
  timeout          = local.helm_timeout

  values = [
    yamlencode({
      gatewayClassName = "envoy"
      serviceType      = var.gateway_service_type
      nodeSelector     = local.system_node_labels
    })
  ]

  depends_on = [helm_release.envoy_gateway]
}

# ─── KServe ───────────────────────────────────────────────────────────────────
# Control plane in Standard mode (plain Deployments, no Knative/Istio), routed
# through the Gateway API, plus the LLMInferenceService (llm-d) controller below. Three
# releases: the CRDs are separate so the controller can be upgraded or removed
# without touching every InferenceService in the cluster.

resource "kubernetes_namespace_v1" "kserve" {
  metadata {
    name = "kserve"
    labels = merge(local.namespace_labels, {
      "app.kubernetes.io/name" = "kserve"
      # KServe's webhooks skip namespaces labelled control-plane, so no
      # InferenceService may live here.
      "control-plane" = "kserve-controller-manager"
    })
  }
}

resource "helm_release" "kserve_crd" {
  name       = "kserve-crd"
  repository = "oci://ghcr.io/kserve/charts"
  chart      = "kserve-crd"
  version    = local.chart_versions.kserve
  namespace  = kubernetes_namespace_v1.kserve.metadata[0].name

  create_namespace = false
  wait             = true
  atomic           = true
  cleanup_on_fail  = true
  max_history      = 5
  timeout          = local.helm_timeout
}

resource "helm_release" "kserve" {
  name       = "kserve"
  repository = "oci://ghcr.io/kserve/charts"
  chart      = "kserve-resources"
  version    = local.chart_versions.kserve
  namespace  = kubernetes_namespace_v1.kserve.metadata[0].name

  create_namespace = false
  wait             = true
  wait_for_jobs    = true
  atomic           = true
  cleanup_on_fail  = true
  max_history      = 5
  timeout          = local.helm_timeout

  values = [file("${path.module}/values/kserve.yaml")]

  depends_on = [
    helm_release.kserve_crd,
    helm_release.cert_manager,
    helm_release.gateway_class,
    helm_release.hami,
  ]
}

# LLMInferenceService (llm-d): KServe's API for LLM serving on upstream vLLM.
# Its CRDs and controller are separate charts; the shared resources (config,
# storage container, cert-manager issuer) already come from kserve-resources.
resource "helm_release" "kserve_llmisvc_crd" {
  name       = "kserve-llmisvc-crd"
  repository = "oci://ghcr.io/kserve/charts"
  chart      = "kserve-llmisvc-crd"
  version    = local.chart_versions.kserve
  namespace  = kubernetes_namespace_v1.kserve.metadata[0].name

  create_namespace = false
  wait             = true
  atomic           = true
  cleanup_on_fail  = true
  max_history      = 5
  timeout          = local.helm_timeout

  # Both CRD charts ship clusterstoragecontainers; install them one at a time.
  depends_on = [helm_release.kserve_crd]
}

# The LLMInferenceServiceConfig presets (vLLM image and command, router route,
# scheduler) that every LLMInferenceService is merged with.
resource "helm_release" "runtime_configs" {
  name       = "kserve-runtime-configs"
  repository = "oci://ghcr.io/kserve/charts"
  chart      = "kserve-runtime-configs"
  version    = local.chart_versions.kserve
  namespace  = kubernetes_namespace_v1.kserve.metadata[0].name

  create_namespace = false
  wait             = true
  atomic           = true
  cleanup_on_fail  = true
  max_history      = 5
  timeout          = local.helm_timeout

  values = [file("${path.module}/values/kserve-runtime-configs.yaml")]

  # Not after the controller: its webhook refuses to delete these well-known
  # configs, so on destroy the controller (kserve_llmisvc) must go first.
  depends_on = [helm_release.kserve_llmisvc_crd]
}

# Destroy only: removes the finalizers the (by then deleted) controller left on
# the presets, so uninstalling runtime_configs does not hang. Destroyed after
# kserve_llmisvc (which depends on it) and before runtime_configs.
resource "terraform_data" "llmisvc_config_guard" {
  input = linode_lke_cluster.gpu_cluster.kubeconfig

  provisioner "local-exec" {
    when        = destroy
    command     = "${path.module}/scripts/strip-llmisvc-finalizers.sh"
    environment = { LKE_KUBECONFIG_B64 = self.input }
  }

  depends_on = [helm_release.runtime_configs]
}

resource "helm_release" "kserve_llmisvc" {
  name       = "kserve-llmisvc"
  repository = "oci://ghcr.io/kserve/charts"
  chart      = "kserve-llmisvc-resources"
  version    = local.chart_versions.kserve
  namespace  = kubernetes_namespace_v1.kserve.metadata[0].name

  create_namespace = false
  wait             = true
  wait_for_jobs    = true
  atomic           = true
  cleanup_on_fail  = true
  max_history      = 5
  timeout          = local.helm_timeout

  values = [file("${path.module}/values/kserve-llmisvc.yaml")]

  depends_on = [helm_release.kserve_llmisvc_crd, helm_release.kserve, terraform_data.llmisvc_config_guard]
}

# Custom ClusterServingRuntime for llama.cpp (a custom resource whose CRD comes
# from kserve-crd, hence a local chart, as above).
resource "helm_release" "kserve_runtimes" {
  name      = "kserve-runtimes"
  chart     = "${path.module}/charts/kserve-runtimes"
  namespace = kubernetes_namespace_v1.kserve.metadata[0].name

  create_namespace = false
  wait             = true
  atomic           = true
  cleanup_on_fail  = true
  max_history      = 5
  timeout          = local.helm_timeout

  # The provider does not notice edits to a local chart's files. Values passed
  # explicitly show up in the plan; for a template change, bump the chart version.
  values = [file("${path.module}/charts/kserve-runtimes/values.yaml")]

  depends_on = [helm_release.kserve]
}

# ─── Argo CD ──────────────────────────────────────────────────────────────────
# GitOps. Owns the model: the "vllm" Application syncs gitops/vllm from this
# repository, so changing the model is a Git commit, not a `tofu apply`.

resource "kubernetes_namespace_v1" "argo_cd" {
  metadata {
    name   = "argocd"
    labels = merge(local.namespace_labels, { "app.kubernetes.io/name" = "argo-cd" })
  }
}

resource "helm_release" "argo_cd" {
  name       = "argo-cd"
  repository = "https://argoproj.github.io/argo-helm"
  chart      = "argo-cd"
  version    = local.chart_versions.argo_cd
  namespace  = kubernetes_namespace_v1.argo_cd.metadata[0].name

  create_namespace = false
  wait             = true
  wait_for_jobs    = true
  atomic           = true
  cleanup_on_fail  = true
  max_history      = 5
  timeout          = local.helm_timeout

  values = [file("${path.module}/values/argo-cd.yaml")]

  depends_on = [helm_release.kube_prometheus_stack]
}

# The model namespace is created here, not by Argo CD, so the credentials for
# the weights bucket can exist before the first sync. KServe's storage
# initializer reads s3:// credentials from a Secret with these annotations that
# is attached to the pod's ServiceAccount (gitops/vllm/serviceaccount.yaml).
resource "kubernetes_namespace_v1" "model" {
  metadata {
    name   = local.model_namespace
    labels = merge(local.namespace_labels, { "app.kubernetes.io/name" = "vllm" })
  }
}

resource "kubernetes_secret_v1" "model_s3" {
  count = var.model_s3_access_key == "" ? 0 : 1

  metadata {
    name      = "model-s3"
    namespace = kubernetes_namespace_v1.model.metadata[0].name
    annotations = {
      "serving.kserve.io/s3-endpoint"  = local.model_s3_endpoint
      "serving.kserve.io/s3-region"    = "de-fra-1"
      "serving.kserve.io/s3-usehttps"  = "1"
      "serving.kserve.io/s3-verifyssl" = "1"
    }
  }

  data = {
    AWS_ACCESS_KEY_ID     = var.model_s3_access_key
    AWS_SECRET_ACCESS_KEY = var.model_s3_secret_key
  }
}

# Model weights. Outlives the pod and the GPU node (gpu-down.sh / gpu-up.sh);
# `tofu destroy` deletes it. Owned by OpenTofu, not Argo CD, so deleting the
# Application to free the GPU does not delete ~32 GB of downloads.
resource "kubernetes_persistent_volume_claim_v1" "model_cache" {
  metadata {
    name      = local.model_cache_claim
    namespace = kubernetes_namespace_v1.model.metadata[0].name
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "linode-block-storage"
    resources {
      requests = {
        storage = local.model_cache_size
      }
    }
  }

  # May stay unbound until the model pod is scheduled.
  wait_until_bound = false

  # On an upgrade the pod waits for this claim, so creating it last makes sure the
  # pod starts with the updated runtime arguments.
  depends_on = [helm_release.kserve_runtimes]
}

# The bootstrap Application (a custom resource, hence a local chart, as above).
# It carries Argo CD's resources finalizer, so destroying this release deletes
# the InferenceService it synced. That is why it depends on KServe: on
# `tofu destroy` the InferenceService must go while KServe still runs.
resource "helm_release" "applications" {
  name      = "argo-cd-applications"
  chart     = "${path.module}/charts/argo-cd-apps"
  namespace = kubernetes_namespace_v1.argo_cd.metadata[0].name

  create_namespace = false
  wait             = true
  atomic           = true
  cleanup_on_fail  = true
  max_history      = 5
  timeout          = local.helm_timeout

  values = [
    yamlencode({
      applications = [{
        name            = "vllm"
        namespace       = local.model_namespace
        repo_url        = var.gitops_repo_url
        target_revision = var.gitops_target_revision
        path            = local.gitops_path
      }]
    })
  ]

  depends_on = [
    helm_release.argo_cd,
    helm_release.kserve_llmisvc,
    helm_release.kserve_runtimes,
    kubernetes_persistent_volume_claim_v1.model_cache,
    kubernetes_secret_v1.model_s3,
  ]
}

# ─── Tailscale (optional) ─────────────────────────────────────────────────────
# Private HTTPS address for the model on your tailnet. Skipped unless the
# tailscale_oauth_* variables are set.

resource "kubernetes_namespace_v1" "tailscale" {
  count = local.tailscale_enabled ? 1 : 0

  metadata {
    name   = "tailscale"
    labels = merge(local.namespace_labels, { "app.kubernetes.io/name" = "tailscale-operator" })
  }
}

# The chart mounts a Secret with this fixed name when its own oauth.* values are
# empty, which keeps the credentials out of the Helm release.
resource "kubernetes_secret_v1" "tailscale_oauth" {
  count = local.tailscale_enabled ? 1 : 0

  metadata {
    name      = "operator-oauth"
    namespace = kubernetes_namespace_v1.tailscale[0].metadata[0].name
  }

  data = {
    client_id     = var.tailscale_oauth_client_id
    client_secret = var.tailscale_oauth_client_secret
  }
}

resource "helm_release" "tailscale_operator" {
  count = local.tailscale_enabled ? 1 : 0

  name       = "tailscale-operator"
  repository = "https://pkgs.tailscale.com/helmcharts"
  chart      = "tailscale-operator"
  version    = local.chart_versions.tailscale_operator
  namespace  = kubernetes_namespace_v1.tailscale[0].metadata[0].name

  create_namespace = false
  wait             = true
  wait_for_jobs    = true
  atomic           = true
  cleanup_on_fail  = true
  max_history      = 5
  timeout          = local.helm_timeout

  values = [file("${path.module}/values/tailscale-operator.yaml")]

  depends_on = [kubernetes_secret_v1.tailscale_oauth]
}

# Straight to llama-server, not through Envoy: KServe's HTTPRoute only matches
# the kserve.local host name. llama-server has no authentication, so the tailnet
# (and its access controls) decides who can use the model.
resource "kubernetes_service_v1" "model_tailnet" {
  count = local.tailscale_enabled ? 1 : 0

  metadata {
    name      = "model-tailnet"
    namespace = kubernetes_namespace_v1.model.metadata[0].name
  }

  spec {
    selector = { "app.kubernetes.io/name" = local.inference_service }
    port {
      name        = "http"
      port        = 80
      target_port = 8080
    }
  }
}

# Depends on the operator so that, on destroy, the operator is still there to
# remove the proxy and its tailnet device.
resource "kubernetes_ingress_v1" "model_tailnet" {
  count = local.tailscale_enabled ? 1 : 0

  metadata {
    name      = "model-tailnet"
    namespace = kubernetes_namespace_v1.model.metadata[0].name
  }

  spec {
    ingress_class_name = "tailscale"
    default_backend {
      service {
        name = kubernetes_service_v1.model_tailnet[0].metadata[0].name
        port {
          number = 80
        }
      }
    }
    tls {
      hosts = [local.tailnet_hostname]
    }
  }

  depends_on = [helm_release.tailscale_operator]
}
