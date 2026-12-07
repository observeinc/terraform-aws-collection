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

run "default_include_all" {
  command = plan
  variables {
    name   = "some-test"
    bucket = "my-example-test"
  }
}

run "test_mutually_exclusive_args" {
  command = plan
  variables {
    name   = "some-test"
    bucket = "my-example-test"

    include_resource_types = ["AWS::EC2::Hohoho"]
    exclude_resource_types = ["AWS::EC2::Instance"]
  }

  expect_failures = [
    aws_config_configuration_recorder.this
  ]
}
