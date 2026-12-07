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
