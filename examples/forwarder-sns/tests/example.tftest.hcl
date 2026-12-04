# CI test tag (OIDC test only)
provider "aws" {
  default_tags {
    tags = {
      "aayoubi-test-ci-oidc" = "true"
    }
  }
}

# only verifies module can be installed and removed correctly
run "install" {
}
