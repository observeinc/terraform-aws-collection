# CI tags (OIDC test only). ci-run-id lets the cleanup jobs find this run's
# resources; set via TF_VAR_ci_run_id=github.run_id, "local" otherwise.
variable "ci_run_id" {
  type    = string
  default = "local"
}

provider "aws" {
  default_tags {
    tags = {
      "aayoubi-test-ci-oidc" = "true"
      "ci-run-id"            = var.ci_run_id
    }
  }
}

run "install" {
  variables {
    observe_customer = "1"
    observe_token    = "dskey:secret"

    # CI only: keep the trail in the test region (default is multi-region)
    cloudtrail_is_multi_region_trail = false
  }
}
