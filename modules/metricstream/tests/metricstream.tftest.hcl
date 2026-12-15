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

run "create_bucket" {
  module {
    source = "../testing/s3_bucket"
  }

  variables {
    setup = run.setup
  }
}

run "install" {
  variables {
    name       = run.setup.id
    bucket_arn = run.create_bucket.arn
  }
}

run "update_filters" {
  variables {
    name       = run.setup.id
    bucket_arn = run.create_bucket.arn
    include_filters = [
      {
        namespace    = "AWS/RDS"
        metric_names = []
      },
      {
        namespace = "AWS/EC2"
        metric_names = [
          "DiskWriteBytes",
        ]
      },
    ]
  }
}

run "enable_tag_enrichment" {
  variables {
    name                  = run.setup.id
    bucket_arn            = run.create_bucket.arn
    enable_tag_enrichment = true
    sam_release_version   = "2.13.0"
  }

  assert {
    condition     = length(aws_lambda_function.metrictag) == 1
    error_message = "metrictag Lambda should be created when tag enrichment is enabled"
  }

  assert {
    condition     = one(aws_kinesis_firehose_delivery_stream.this.extended_s3_configuration[*].processing_configuration[0].enabled) == true
    error_message = "Firehose processing configuration should be enabled when tag enrichment is enabled"
  }
}
