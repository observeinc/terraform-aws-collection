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

  variables {
    id_length = 50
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
    name = run.setup.id
    destination = {
      arn    = run.create_bucket.access_point.arn
      bucket = run.create_bucket.access_point.alias
      prefix = ""
    }

    configsubscription = {
      delivery_bucket_name = run.create_bucket.access_point.bucket
    }

    config = {
      include_resource_types = ["*"]
    }

    logwriter = {
      log_group_name_patterns         = ["*"]
      exclude_log_group_name_patterns = ["^/aws/elasticbeanstalk"]
      lambda_timeout                  = 600
    }

    metricstream = {
      include_filters = [
        {
          namespace = "AWS/RDS"
        }
      ]
    }
  }
}
