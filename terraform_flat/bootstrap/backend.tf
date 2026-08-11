terraform {
  backend "azurerm" {
    resource_group_name  = "rg_sb_eastus_308450_1_178644434277"
    storage_account_name = "dp300bd"
    container_name       = "terraform-state-files"
    key                  = "bootstrap.tfstate"
  }
}
