terraform {
  backend "azurerm" {

    resource_group_name  = "rg_sb_eastus_308450_1_178661372664"
    storage_account_name = "dp300qh"
    container_name       = "terraform-state-files"
    key                  = "flat_directory.tfstate"
  }
}
