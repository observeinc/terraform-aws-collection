# CI test tag (OIDC test only)
provider "aws" {
  default_tags {
    tags = {
      "aayoubi-test-ci-oidc" = "true"
    }
  }
}

mock_provider "observe" {
  source = "../../modules/testing/observe_mock"
}

# only verifies module can be installed and removed correctly
run "install" {}
