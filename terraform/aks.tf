locals {
  common_tags = merge(
    {
      project = var.cluster_name
    },
    var.tags
  )
}

resource "azurerm_resource_group" "this" {
  name     = "rg-${var.cluster_name}"
  location = var.location
  tags     = local.common_tags
}

resource "azurerm_kubernetes_cluster" "this" {
  name                = var.cluster_name
  location            = azurerm_resource_group.this.location
  resource_group_name = azurerm_resource_group.this.name
  dns_prefix          = var.cluster_name
  kubernetes_version  = var.kubernetes_version
  sku_tier            = "Free" # $0 control plane (no SLA — ideal for dev/demo)

  identity {
    type = "SystemAssigned"
  }

  # Required CPU system pool: runs CoreDNS and GPU Operator controllers, keeping
  # cluster overhead off the expensive GPU node.
  default_node_pool {
    name       = "system"
    vm_size    = var.system_vm_size
    node_count = 1
  }

  tags = local.common_tags
}

# Dedicated GPU node pool.
# - gpu_driver = "None": Azure does NOT install an NVIDIA driver; the GPU Operator
#   Helm chart owns the full stack (driver + toolkit + device plugin + DCGM + GFD).
# - os_sku = "Ubuntu2204": pins containerd 1.7 so GPU Operator toolkit edits don't hit
#   containerd 2.x's drop-in config version check ("NotReady" / containerd://unknown).
# - No availability zones set: T4 SKUs frequently have zones=none in many regions.
resource "azurerm_kubernetes_cluster_node_pool" "gpu" {
  name                  = "gpu"
  kubernetes_cluster_id = azurerm_kubernetes_cluster.this.id
  vm_size               = var.gpu_vm_size
  node_count            = var.gpu_node_count
  gpu_driver            = "None"
  os_sku                = var.gpu_node_os_sku
  os_disk_size_gb       = var.gpu_os_disk_size_gb

  node_labels = {
    workload = "gpu"
  }

  node_taints = ["nvidia.com/gpu=present:NoSchedule"]

  tags = local.common_tags

  # Allow operational scaling via scripts/gpu-nodes-scaling.sh (0 <-> 1)
  # without the next `terraform apply` silently scaling the GPU node back up.
  lifecycle {
    ignore_changes = [node_count]
  }
}

# Optional monthly cost guardrail on the resource group (disabled by default).
# Prevents a forgotten GPU node (~$0.68/hr) from burning through your budget unnoticed.
resource "azurerm_consumption_budget_resource_group" "monthly" {
  count             = var.budget_amount > 0 && length(var.budget_contact_emails) > 0 && var.budget_start_date != null ? 1 : 0
  name              = "budget-${var.cluster_name}"
  resource_group_id = azurerm_resource_group.this.id

  amount     = var.budget_amount
  time_grain = "Monthly"

  time_period {
    start_date = var.budget_start_date
  }

  notification {
    enabled        = true
    threshold      = 80.0
    operator       = "GreaterThan"
    threshold_type = "Actual"
    contact_emails = var.budget_contact_emails
  }

  notification {
    enabled        = true
    threshold      = 100.0
    operator       = "GreaterThan"
    threshold_type = "Forecasted"
    contact_emails = var.budget_contact_emails
  }
}
