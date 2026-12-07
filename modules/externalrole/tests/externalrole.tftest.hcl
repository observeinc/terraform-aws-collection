# CI tags (OIDC test only). ci-run-id lets the cleanup jobs find this run's
# resources. Requires TF_VAR_ci_run_id (CI sets it to github.run_id; set any
# value when running locally). A test-file default would override it.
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

# TEMPORARY (run B): forced failure to test fail-fast:false + cleanup-run. Revert after.
run "temp_forced_failure" {
  command = plan
  assert {
    condition     = false
    error_message = "intentional failure for CI cleanup test"
  }
}
