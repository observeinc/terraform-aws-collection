# CI test tag (OIDC test only)
provider "aws" {
  default_tags {
    tags = {
      "aayoubi-test-ci-oidc" = "true"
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
