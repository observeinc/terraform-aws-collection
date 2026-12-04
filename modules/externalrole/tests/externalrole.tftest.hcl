# CI test tag (OIDC test only)
provider "aws" {
  default_tags {
    tags = {
      "aayoubi-test-ci-oidc" = "true"
    }
  }
}

run "setup" {
  module {
    source = "../testing/setup"
  }
}

run "install" {
  variables {
    name                   = run.setup.id
    observe_aws_account_id = "158067661102"
    datastream_ids         = ["4100001"]
    allowed_actions = [
      "cloudwatch:ListMetrics",
    ]
  }
}
