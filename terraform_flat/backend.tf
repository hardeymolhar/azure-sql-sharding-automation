terraform {
  backend "azurerm" {

    resource_group_name  = "rg_sb_eastus_308450_1_17861082016"
    storage_account_name = "dp300yb"
    container_name       = "terraform-state-files"
    key                  = "flat_directory.tfstate"
  }
}
