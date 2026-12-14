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
