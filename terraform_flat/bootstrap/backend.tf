terraform {
  backend "azurerm" {
    resource_group_name  = "rg_sb_eastus_308450_1_178684215620"
    storage_account_name = "dp300um"
    container_name       = "terraform-state-files"
    key                  = "bootstrap.tfstate"
  }
}
