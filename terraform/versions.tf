terraform {
  required_version = ">= 1.6"

  required_providers {
    landscape = {
      source  = "jansdhillon/landscape"
      version = "~> 0.1"
    }
    # Generic REST provider for Landscape v2 endpoints that have no
    # dedicated resource in the `landscape` provider above (e.g. reboot
    # profiles) — see terraform/reboot_profiles.tf.
    restapi = {
      source  = "Mastercard/restapi"
      version = ">= 3.0.0, < 4.0.0"
    }
  }
}
