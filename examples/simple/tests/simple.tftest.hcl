# CI tags. The CI role may only change or delete IAM roles/policies that carry
# obs-tf-aws-collection-ci; ci-run-id lets the cleanup jobs find this run's
# resources. Requires TF_VAR_ci_run_id (CI sets it to github.run_id; set any
# value when running locally). A test-file default would override it.
provider "aws" {
  default_tags {
    tags = {
      "obs-tf-aws-collection-ci" = "true"
      "ci-run-id"                = var.ci_run_id
    }
  }
}

run "install" {
  variables {
    observe_customer = "1"
    observe_token    = "dskey:secret"

    # CI only: keep the trail in the test region (example default is multi-region)
    cloudtrail_is_multi_region_trail = false
  }
}
