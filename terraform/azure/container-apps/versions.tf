terraform {
  required_version = ">= 1.11"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = ">= 4.70, < 5.0"
    }
    # Only the OTLP data collection rule (telemetry.tf): azurerm cannot express
    # its direct OTLP sources yet.
    azapi = {
      source  = "Azure/azapi"
      version = ">= 2.11, < 3.0"
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.6, < 4.0"
    }
    time = {
      source  = "hashicorp/time"
      version = ">= 0.13, < 1.0"
    }
  }
}
