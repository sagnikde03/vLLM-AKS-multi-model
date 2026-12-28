provider "azurerm" {
  features {}

  # Subscription + tenant are read from your local `az login` session (or ARM_* env vars).
  # Disable bulk auto-registration so a fresh subscription does not 409-throttle.
  # Register the 4 required resource providers explicitly (see scripts/preflight.sh).
  resource_provider_registrations = "none"
}

# Authenticate kubernetes and helm providers using the admin kube_config exported
# by the AKS cluster resource (certificate-based — no exec/kubelogin plugin needed).
provider "kubernetes" {
  host                   = azurerm_kubernetes_cluster.this.kube_config[0].host
  client_certificate     = base64decode(azurerm_kubernetes_cluster.this.kube_config[0].client_certificate)
  client_key             = base64decode(azurerm_kubernetes_cluster.this.kube_config[0].client_key)
  cluster_ca_certificate = base64decode(azurerm_kubernetes_cluster.this.kube_config[0].cluster_ca_certificate)
}

provider "helm" {
  kubernetes {
    host                   = azurerm_kubernetes_cluster.this.kube_config[0].host
    client_certificate     = base64decode(azurerm_kubernetes_cluster.this.kube_config[0].client_certificate)
    client_key             = base64decode(azurerm_kubernetes_cluster.this.kube_config[0].client_key)
    cluster_ca_certificate = base64decode(azurerm_kubernetes_cluster.this.kube_config[0].cluster_ca_certificate)
  }
}
