output "cluster_name" {
  description = "AKS cluster name."
  value       = azurerm_kubernetes_cluster.this.name
}

output "resource_group" {
  description = "Resource group holding all Terraform-managed project resources."
  value       = azurerm_resource_group.this.name
}

output "location" {
  description = "Azure region where the cluster is deployed."
  value       = azurerm_resource_group.this.location
}

output "gpu_node_pool" {
  description = "Name of the dedicated GPU node pool."
  value       = azurerm_kubernetes_cluster_node_pool.gpu.name
}

output "configure_kubectl" {
  description = "Run this command to configure kubectl for the cluster."
  value       = "az aks get-credentials --resource-group ${azurerm_resource_group.this.name} --name ${azurerm_kubernetes_cluster.this.name} --overwrite-existing"
}

output "budget_enabled" {
  description = "Whether the optional resource group monthly cost budget alert is configured."
  value       = length(azurerm_consumption_budget_resource_group.monthly) > 0
}
