variable "location" {
  description = "Azure region with approved NCASv3_T4 GPU quota and SKU capacity (e.g. australiacentral, eastus, westus2)."
  type        = string
  default     = "eastus"
}

variable "cluster_name" {
  description = "AKS cluster name (resource group will be rg-<cluster_name>)."
  type        = string
  default     = "vllm-aks"
}

variable "kubernetes_version" {
  description = "AKS Kubernetes version. null = AKS default for the selected region."
  type        = string
  default     = null
}

variable "system_vm_size" {
  description = "CPU system node pool VM size (CoreDNS, GPU Operator controllers). Confirm DSv3 quota in your region."
  type        = string
  default     = "Standard_D2s_v3"
}

variable "gpu_vm_size" {
  description = "GPU node pool VM size. Standard_NC4as_T4_v3 = 1x NVIDIA T4 (15 GiB usable VRAM, 4 vCPU, 28 GiB RAM)."
  type        = string
  default     = "Standard_NC4as_T4_v3"
}

variable "gpu_node_count" {
  description = "Initial number of GPU nodes. Subsequent scaling via scripts/gpu-nodes-scaling.sh is ignored by Terraform lifecycle rules to avoid drift fights (4 NCASv3_T4 vCPUs per node)."
  type        = number
  default     = 1

  validation {
    condition     = var.gpu_node_count >= 0 && var.gpu_node_count <= 10
    error_message = "gpu_node_count must be between 0 and 10."
  }
}

variable "gpu_os_disk_size_gb" {
  description = "OS disk size (GiB) for the GPU node pool. Sized generously for the ~11 GB vLLM image, NVIDIA driver container, and cached layers."
  type        = number
  default     = 128

  validation {
    condition     = var.gpu_os_disk_size_gb >= 64
    error_message = "gpu_os_disk_size_gb must be at least 64 GiB."
  }
}

variable "gpu_node_os_sku" {
  description = "OS SKU for the GPU node pool. Pinned to Ubuntu2204 (containerd 1.7) to avoid containerd 2.x drop-in version mismatch with the GPU Operator toolkit."
  type        = string
  default     = "Ubuntu2204"
}

variable "gpu_operator_version" {
  description = "Pinned NVIDIA GPU Operator Helm chart version."
  type        = string
  default     = "v26.3.2"
}

variable "budget_amount" {
  description = "Optional monthly USD budget alert threshold on the resource group. Set > 0 together with budget_contact_emails and budget_start_date to enable."
  type        = number
  default     = 0

  validation {
    condition     = var.budget_amount >= 0
    error_message = "budget_amount must be >= 0."
  }
}

variable "budget_contact_emails" {
  description = "Email addresses notified when resource group spend exceeds 80% (actual) or 100% (forecasted) of budget_amount."
  type        = list(string)
  default     = []
}

variable "budget_start_date" {
  description = "RFC3339 start date (first day of current or future month, e.g. \"2026-12-01T00:00:00Z\") required when budget_amount > 0."
  type        = string
  default     = null

  validation {
    condition     = var.budget_start_date == null || can(regex("^[0-9]{4}-[0-9]{2}-01T00:00:00Z$", var.budget_start_date))
    error_message = "budget_start_date must be null or the first day of a month in RFC3339 format (YYYY-MM-01T00:00:00Z)."
  }
}

variable "tags" {
  description = "Extra tags merged with project=<cluster_name>."
  type        = map(string)
  default     = {}
}
