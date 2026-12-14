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

variables {
  override_match        = "example"
  override_content_type = "application/x-csv;delimiter=space"
}

run "setup" {
  module {
    source = "../testing/setup"
  }
}

run "create_bucket" {
  module {
    source = "../testing/s3_bucket"
  }

  variables {
    setup = run.setup
  }
}

run "install_forwarder" {
  variables {
    name = run.setup.id
    destination = {
      bucket = run.create_bucket.id
    }
    source_bucket_names = [for source in ["sns", "sqs", "eventbridge"] : "${run.setup.short}-${source}"]
    source_topic_arns   = ["arn:aws:sns:${run.setup.region}:${run.setup.account_id}:*"]
    content_type_overrides = [
      {
        pattern      = var.override_match
        content_type = var.override_content_type
      }
    ]
  }
}

run "update_forwarder" {
  variables {
    name = run.setup.id
    destination = {
      uri = "https://localhost:8080"
    }
    source_bucket_names = [for source in ["sns", "sqs", "eventbridge"] : "${run.setup.short}-${source}"]
    source_topic_arns   = ["arn:aws:sns:${run.setup.region}:${run.setup.account_id}:*"]
  }
}
