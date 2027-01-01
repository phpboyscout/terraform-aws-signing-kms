# Renders the real key policy document offline. Every resource and every
# data source that would call AWS is overridden, so only the
# aws_iam_policy_document data sources are evaluated, and they compute
# locally.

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

override_resource {
  target = aws_iam_role.signer
  values = { arn = "arn:aws:iam::111111111111:role/test-signing-signer" }
}

override_resource {
  target = aws_kms_key.this
  values = { arn = "arn:aws:kms:eu-west-2:111111111111:key/test", key_id = "test" }
}

override_resource {
  target = aws_kms_alias.this
}

variables {
  name                   = "test-signing"
  oidc_provider_arn      = "arn:aws:iam::111111111111:oidc-provider/gitlab.com"
  ci_subject_filters     = ["project_path:phpboyscout/example:ref_type:tag:ref:v*"]
  key_administrator_arns = ["arn:aws:iam::111111111111:role/operator"]
  automation_role_arn    = "arn:aws:iam::111111111111:role/infra-apply"
}

run "key_policy" {
  command = apply

  assert {
    condition = one([
      for s in jsondecode(data.aws_iam_policy_document.key_policy.json).Statement : s
      if s.Sid == "DenySignExceptSigner"
      && s.Effect == "Deny"
      && s.Action == "kms:Sign"
      && s.Condition.ArnNotEquals["aws:PrincipalArn"] == "arn:aws:iam::111111111111:role/test-signing-signer"
    ]) != null
    error_message = "every principal but the signer role must be denied kms:Sign"
  }

  assert {
    condition = one([
      for s in jsondecode(data.aws_iam_policy_document.key_policy.json).Statement : s
      if s.Sid == "DenyPutKeyPolicyExceptAutomation"
      && s.Effect == "Deny"
      && s.Action == "kms:PutKeyPolicy"
      && s.Condition.ArnNotEquals["aws:PrincipalArn"] == "arn:aws:iam::111111111111:role/infra-apply"
    ]) != null
    error_message = "every principal but the automation role must be denied kms:PutKeyPolicy"
  }

  assert {
    condition = alltrue([
      for a in one([
        for s in jsondecode(data.aws_iam_policy_document.key_policy.json).Statement : s.Action
        if s.Sid == "KeyAdministrators"
      ]) : !contains(["kms:Sign", "kms:GetPublicKey", "kms:PutKeyPolicy", "kms:CreateGrant"], a) && !strcontains(a, "*")
    ])
    error_message = "KeyAdministrators must be an explicit list without Sign, GetPublicKey, PutKeyPolicy, CreateGrant or wildcards"
  }

  assert {
    condition = one([
      for s in jsondecode(data.aws_iam_policy_document.key_policy.json).Statement : s
      if s.Sid == "DenyKeyDestructionExceptAdministrators"
      && s.Effect == "Deny"
      && s.Principal == { AWS = "*" }
      && toset(s.Action) == toset(["kms:DisableKey", "kms:ScheduleKeyDeletion"])
      && toset(s.Condition.ArnNotEquals["aws:PrincipalArn"]) == toset(["arn:aws:iam::111111111111:role/infra-apply", "arn:aws:iam::111111111111:role/operator"])
    ]) != null
    error_message = "only the automation role and the key administrators may disable or delete the key"
  }
}

run "no_mint_principal_by_default" {
  command = apply

  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.key_policy.json).Statement : s
      if s.Sid == "MintSign"
    ]) == 0
    error_message = "MintSign must be absent when mint_principal_arns is empty"
  }

  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.key_policy.json).Statement : s
      if startswith(s.Sid, "DenyMintSign")
    ]) == 0
    error_message = "the mint Denies must be absent when mint_principal_arns is empty"
  }
}

run "mint_principal_may_sign" {
  command = apply

  variables {
    mint_principal_arns = ["arn:aws:iam::111111111111:role/pbs-test-key-ceremony"]
  }

  assert {
    condition = one([
      for s in jsondecode(data.aws_iam_policy_document.key_policy.json).Statement : s
      if s.Sid == "MintSign"
      && s.Effect == "Allow"
      && s.Principal.AWS == "arn:aws:iam::111111111111:role/pbs-test-key-ceremony"
      && contains(s.Action, "kms:Sign")
    ]) != null
    error_message = "a mint principal must be allowed kms:Sign"
  }

  assert {
    condition = one([
      for s in jsondecode(data.aws_iam_policy_document.key_policy.json).Statement : s
      if s.Sid == "DenySignExceptSigner"
      && toset(s.Condition.ArnNotEquals["aws:PrincipalArn"]) == toset([
        "arn:aws:iam::111111111111:role/test-signing-signer",
        "arn:aws:iam::111111111111:role/pbs-test-key-ceremony",
      ])
    ]) != null
    error_message = "the Sign Deny must except the signer role and the mint principal, and no one else"
  }

  assert {
    condition = one([
      for s in jsondecode(data.aws_iam_policy_document.key_policy.json).Statement : s
      if s.Sid == "DenyMintSignExceptDigest"
      && s.Effect == "Deny"
      && s.Condition.ArnEquals["aws:PrincipalArn"] == "arn:aws:iam::111111111111:role/pbs-test-key-ceremony"
      && s.Condition.StringNotEquals["kms:MessageType"] == "DIGEST"
    ]) != null
    error_message = "a mint principal must be denied Sign on anything but a DIGEST"
  }

  assert {
    condition = one([
      for s in jsondecode(data.aws_iam_policy_document.key_policy.json).Statement : s
      if s.Sid == "DenyMintSignExceptDigestSha256"
      && s.Effect == "Deny"
      && s.Condition.ArnEquals["aws:PrincipalArn"] == "arn:aws:iam::111111111111:role/pbs-test-key-ceremony"
      && s.Condition.StringNotEquals["kms:SigningAlgorithm"] == "RSASSA_PKCS1_V1_5_SHA_256"
    ]) != null
    error_message = "a mint principal must be denied Sign with any algorithm but RSASSA_PKCS1_V1_5_SHA_256"
  }
}

run "every_mint_principal_is_held_to_the_mint" {
  command = apply

  variables {
    mint_principal_arns = [
      "arn:aws:iam::111111111111:role/pbs-test-key-ceremony",
      "arn:aws:iam::111111111111:role/pbs-test-key-ceremony-spare",
    ]
  }

  assert {
    condition = toset(flatten([one([
      for s in jsondecode(data.aws_iam_policy_document.key_policy.json).Statement : s if s.Sid == "MintSign"
    ]).Principal.AWS])) == toset(var.mint_principal_arns)
    error_message = "every mint principal must be granted Sign"
  }

  assert {
    condition = toset(flatten([one([
      for s in jsondecode(data.aws_iam_policy_document.key_policy.json).Statement : s if s.Sid == "DenyMintSignExceptDigest"
    ]).Condition.ArnEquals["aws:PrincipalArn"]])) == toset(var.mint_principal_arns)
    error_message = "every mint principal must be denied Sign on anything but a DIGEST"
  }

  assert {
    condition = toset(flatten([one([
      for s in jsondecode(data.aws_iam_policy_document.key_policy.json).Statement : s if s.Sid == "DenyMintSignExceptDigestSha256"
    ]).Condition.ArnEquals["aws:PrincipalArn"]])) == toset(var.mint_principal_arns)
    error_message = "every mint principal must be denied Sign with any algorithm but RSASSA_PKCS1_V1_5_SHA_256"
  }
}

run "wildcard_mint_principal_rejected" {
  command = plan

  variables {
    mint_principal_arns = ["arn:aws:iam::111111111111:role/*"]
  }

  expect_failures = [var.mint_principal_arns]
}

run "account_root_mint_principal_rejected" {
  command = plan

  variables {
    mint_principal_arns = ["arn:aws:iam::111111111111:root"]
  }

  expect_failures = [var.mint_principal_arns]
}

run "no_overlap_signer_by_default" {
  command = apply

  assert {
    condition = length([
      for s in jsondecode(data.aws_iam_policy_document.key_policy.json).Statement : s
      if strcontains(s.Sid, "Overlap")
    ]) == 0
    error_message = "the overlap statements must be absent when overlap_signer is null"
  }
}

run "overlap_signer_may_sign_until_it_expires" {
  command = apply

  variables {
    overlap_signer = {
      role_arn   = "arn:aws:iam::111111111111:role/test-signing-v1-signer"
      expires_at = "2099-01-31T00:00:00Z"
    }
  }

  assert {
    condition = one([
      for s in jsondecode(data.aws_iam_policy_document.key_policy.json).Statement : s
      if s.Sid == "OverlapSign"
      && s.Effect == "Allow"
      && toset(s.Action) == toset(["kms:Sign", "kms:GetPublicKey", "kms:DescribeKey"])
      && s.Principal.AWS == "arn:aws:iam::111111111111:role/test-signing-v1-signer"
      && jsonencode(s.Condition) == jsonencode({ DateLessThan = { "aws:CurrentTime" = "2099-01-31T00:00:00Z" } })
    ]) != null
    error_message = "the overlap signer must be allowed the signer's three actions before the end time, and nothing else"
  }

  # Both conditions in one statement: without the role it would deny every
  # signer after the date.
  assert {
    condition = one([
      for s in jsondecode(data.aws_iam_policy_document.key_policy.json).Statement : s
      if s.Sid == "DenyOverlapSignAfterExpiry"
      && s.Effect == "Deny"
      && s.Action == "kms:Sign"
      && s.Principal.AWS == "*"
      && jsonencode(s.Condition) == jsonencode({
        ArnEquals             = { "aws:PrincipalArn" = "arn:aws:iam::111111111111:role/test-signing-v1-signer" }
        DateGreaterThanEquals = { "aws:CurrentTime" = "2099-01-31T00:00:00Z" }
      })
    ]) != null
    error_message = "the overlap signer, and only it, must be denied kms:Sign from the end time"
  }

  assert {
    condition = one([
      for s in jsondecode(data.aws_iam_policy_document.key_policy.json).Statement : s
      if s.Sid == "DenySignExceptSigner"
      && toset(s.Condition.ArnNotEquals["aws:PrincipalArn"]) == toset([
        "arn:aws:iam::111111111111:role/test-signing-signer",
        "arn:aws:iam::111111111111:role/test-signing-v1-signer",
      ])
    ]) != null
    error_message = "the Sign Deny must except the signer role and the overlap signer, and no one else"
  }
}

run "overlap_signer_beside_a_mint_principal" {
  command = apply

  variables {
    mint_principal_arns = ["arn:aws:iam::111111111111:role/pbs-test-key-ceremony"]
    overlap_signer = {
      role_arn   = "arn:aws:iam::111111111111:role/test-signing-v1-signer"
      expires_at = "2099-01-31T00:00:00Z"
    }
  }

  assert {
    condition = one([
      for s in jsondecode(data.aws_iam_policy_document.key_policy.json).Statement : s
      if s.Sid == "DenySignExceptSigner"
      && toset(s.Condition.ArnNotEquals["aws:PrincipalArn"]) == toset([
        "arn:aws:iam::111111111111:role/test-signing-signer",
        "arn:aws:iam::111111111111:role/pbs-test-key-ceremony",
        "arn:aws:iam::111111111111:role/test-signing-v1-signer",
      ])
    ]) != null
    error_message = "the Sign Deny must except the signer role, the mint principal and the overlap signer, and no one else"
  }

  assert {
    condition = alltrue([
      for s in jsondecode(data.aws_iam_policy_document.key_policy.json).Statement :
      s.Condition.ArnEquals["aws:PrincipalArn"] == "arn:aws:iam::111111111111:role/pbs-test-key-ceremony"
      if startswith(s.Sid, "DenyMintSign")
    ])
    error_message = "the mint Denies must name only the mint principals"
  }
}

run "expired_overlap_signer_warns" {
  command = plan

  variables {
    overlap_signer = {
      role_arn   = "arn:aws:iam::111111111111:role/test-signing-v1-signer"
      expires_at = "2020-01-31T00:00:00Z"
    }
  }

  expect_failures = [check.overlap_signer_not_expired]
}

run "wildcard_overlap_signer_rejected" {
  command = plan

  variables {
    overlap_signer = { role_arn = "arn:aws:iam::111111111111:role/*", expires_at = "2099-01-31T00:00:00Z" }
  }

  expect_failures = [var.overlap_signer]
}

run "account_root_overlap_signer_rejected" {
  command = plan

  variables {
    overlap_signer = { role_arn = "arn:aws:iam::111111111111:root", expires_at = "2099-01-31T00:00:00Z" }
  }

  expect_failures = [var.overlap_signer]
}

run "user_overlap_signer_rejected" {
  command = plan

  variables {
    overlap_signer = { role_arn = "arn:aws:iam::111111111111:user/someone", expires_at = "2099-01-31T00:00:00Z" }
  }

  expect_failures = [var.overlap_signer]
}

run "null_overlap_signer_role_rejected" {
  command = plan

  variables {
    overlap_signer = { role_arn = null, expires_at = "2099-01-31T00:00:00Z" }
  }

  expect_failures = [var.overlap_signer]
}

run "null_overlap_expiry_rejected" {
  command = plan

  variables {
    overlap_signer = { role_arn = "arn:aws:iam::111111111111:role/test-signing-v1-signer", expires_at = null }
  }

  expect_failures = [var.overlap_signer]
}

run "impossible_overlap_expiry_rejected" {
  command = plan

  variables {
    overlap_signer = { role_arn = "arn:aws:iam::111111111111:role/test-signing-v1-signer", expires_at = "2027-13-45T99:00:00Z" }
  }

  expect_failures = [var.overlap_signer]
}

run "offset_overlap_expiry_rejected" {
  command = plan

  variables {
    overlap_signer = { role_arn = "arn:aws:iam::111111111111:role/test-signing-v1-signer", expires_at = "2099-01-31T00:00:00+01:00" }
  }

  expect_failures = [var.overlap_signer]
}

run "automation_role_overlap_signer_rejected" {
  command = plan

  variables {
    overlap_signer = { role_arn = "arn:aws:iam::111111111111:role/infra-apply", expires_at = "2099-01-31T00:00:00Z" }
  }

  expect_failures = [aws_kms_key.this]
}

run "mint_principal_overlap_signer_rejected" {
  command = plan

  variables {
    mint_principal_arns = ["arn:aws:iam::111111111111:role/pbs-test-key-ceremony"]
    overlap_signer      = { role_arn = "arn:aws:iam::111111111111:role/pbs-test-key-ceremony", expires_at = "2099-01-31T00:00:00Z" }
  }

  expect_failures = [aws_kms_key.this]
}

run "key_administrator_overlap_signer_rejected" {
  command = plan

  variables {
    overlap_signer = { role_arn = "arn:aws:iam::111111111111:role/operator", expires_at = "2099-01-31T00:00:00Z" }
  }

  expect_failures = [aws_kms_key.this]
}
