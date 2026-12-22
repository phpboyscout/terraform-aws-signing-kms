# Separate from key_policy.tftest.hcl because that file overrides the signer
# role, which would hide an ARN that is unknown on a first plan.

provider "aws" {
  region                      = "eu-west-2"
  access_key                  = "test"
  secret_key                  = "test"
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true
}

override_data {
  target = data.aws_caller_identity.current
  values = { account_id = "111111111111" }
}

override_data {
  target = data.aws_partition.current
  values = { partition = "aws" }
}

variables {
  name                   = "test-signing"
  oidc_provider_arn      = "arn:aws:iam::111111111111:oidc-provider/gitlab.com"
  ci_subject_filters     = ["project_path:phpboyscout/example:ref_type:tag:ref:v*"]
  key_administrator_arns = ["arn:aws:iam::111111111111:role/operator"]
  automation_role_arn    = "arn:aws:iam::111111111111:role/infra-apply"
}

run "own_signer_role_rejected_at_plan" {
  command = plan

  variables {
    overlap_signer = { role_arn = "arn:aws:iam::111111111111:role/test-signing-signer", expires_at = "2099-01-31T00:00:00Z" }
  }

  expect_failures = [aws_kms_key.this]
}
