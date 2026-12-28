resource "helm_release" "gpu_operator" {
  name             = "gpu-operator"
  repository       = "https://helm.ngc.nvidia.com/nvidia"
  chart            = "gpu-operator"
  version          = var.gpu_operator_version
  namespace        = "gpu-operator"
  create_namespace = true

  # GPU Operator owns the driver lifecycle (paired with gpu_driver = "None" in aks.tf).
  set {
    name  = "driver.enabled"
    value = "true"
  }

  # Edit /etc/containerd/config.toml directly instead of writing a versioned drop-in
  # under /etc/containerd/conf.d/ that containerd 2.x can reject.
  set {
    name  = "toolkit.env[0].name"
    value = "CONTAINERD_CONFIG"
  }
  set {
    name  = "toolkit.env[0].value"
    value = "/etc/containerd/config.toml"
  }

  # Allow Operator DaemonSets to schedule onto tainted GPU nodes.
  set {
    name  = "daemonsets.tolerations[0].key"
    value = "nvidia.com/gpu"
  }
  set {
    name  = "daemonsets.tolerations[0].operator"
    value = "Exists"
  }
  set {
    name  = "daemonsets.tolerations[0].effect"
    value = "NoSchedule"
  }

  depends_on = [azurerm_kubernetes_cluster_node_pool.gpu]
}
