terraform {
  # Requires Terraform >= 1.9, < 2.0 (upstream shiqs90/vllm-serving-aks tested on ~> 1.15).
  required_version = ">= 1.9, < 2.0"

  # Default: LOCAL state (no extra cloud account needed to get started).
  # State files are gitignored (*.tfstate). Back them up before switching machines.
  #
  # Option A — Switch to Azure Storage remote backend later:
  # backend "azurerm" {
  #   resource_group_name  = "rg-tfstate"
  #   storage_account_name = "<unique-storage-account>"
  #   container_name       = "tfstate"
  #   key                  = "vllm-aks-multi-model.tfstate"
  # }
  #
  # Option B — Switch to HCP Terraform (Terraform Cloud, local execution mode) later:
  # cloud {
  #   organization = "<your-hcp-org>"
  #   workspaces {
  #     name = "vllm-aks-multi-model"
  #   }
  # }

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.35"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.17"
    }
  }
}
