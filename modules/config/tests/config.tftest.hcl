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
