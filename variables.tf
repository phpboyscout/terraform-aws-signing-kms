variable "name" {
  description = "Short kebab-case identifier for this signing key. Used to derive the IAM role name (`<name>-signer`) and the KMS alias (`alias/<name>`). Pick something descriptive that survives key rotation — e.g. `gtb-release-signing-v1` rather than `gtb-release-signing`."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,63}$", var.name))
    error_message = "name must be 2-64 chars, lowercase alphanumeric + hyphens, starting with a letter."
  }
}

variable "description" {
  description = "Human-readable description applied to the KMS key. Shown in the AWS console and in CloudTrail events; useful for auditors. Defaults to a generic string referencing the key's purpose."
  type        = string
  default     = "Release-binary signing key"
}

variable "key_spec" {
  description = <<-EOT
    KMS asymmetric key spec. Must be a SIGN_VERIFY-capable spec.

    Pick by what verifies the signature, not by preference:

    - `RSA_4096` (default) — for **OpenPGP** signing, such as a
      `checksums.txt.sig` consumed by a gtb-derived tool. OpenPGP is
      RSA-only here for a concrete reason: go-crypto's OpenPGP Ed25519
      branch requires a concrete private key and offers no crypto.Signer
      fall-through, so it cannot be driven by an opaque KMS signer at all.
    - `ECC_NIST_EDWARDS25519` — for **minisign** artefact signing, which
      is what the Rust consumers (cargo-binstall, rtb-update) speak.
      Preferred for new artefact-signing keys. The signer hashes the
      artefact with BLAKE2b-512 and KMS signs the 64-byte digest, so the
      Sign API's 4096-byte message cap never binds and HSM custody is
      identical to the RSA key's.
    - `ECC_NIST_P256` — for **container image** signing in the cosign
      formats (sigillum spec 0005). P-256 rather than Ed25519 because some
      image verifiers, such as Argo CD Image Updater, accept ECDSA keys
      only. Sign with `ECDSA_SHA_256` over a SHA-256 digest.
    - `ECC_NIST_P384` / `P521` — accepted for callers with their own
      envelope format; nothing in this estate uses them.

    Ed25519 IS available for asymmetric signing — earlier versions of this
    module asserted otherwise, which stopped being true at the KMS
    Edwards-curve GA.

    WARNING: this value is ForceNew. Changing it on an existing key
    **destroys and recreates the key**, losing the private half and with it
    the ability to verify anything it signed. Rotate by minting a new key
    (see the module's `enable_key_rotation` note), never by editing this.
  EOT
  type        = string
  default     = "RSA_4096"

  validation {
    condition = contains([
      "RSA_2048",
      "RSA_3072",
      "RSA_4096",
      "ECC_NIST_EDWARDS25519",
      "ECC_NIST_P256",
      "ECC_NIST_P384",
      "ECC_NIST_P521",
    ], var.key_spec)
    error_message = "key_spec must be one of the SIGN_VERIFY asymmetric specs supported by AWS KMS."
  }
}

variable "deletion_window_in_days" {
  description = "Number of days AWS KMS waits between schedule-deletion and actual deletion. Range 7-30. Defaults to the maximum (30) — for a signing key, the longest possible recovery window is the safest default."
  type        = number
  default     = 30

  validation {
    condition     = var.deletion_window_in_days >= 7 && var.deletion_window_in_days <= 30
    error_message = "deletion_window_in_days must be between 7 and 30 (AWS-imposed limits)."
  }
}

variable "oidc_provider_arn" {
  description = "ARN of the IAM OIDC identity provider whose tokens this role trusts. Typically the GitLab OIDC IDP provisioned by `terraform-aws-bootstrap` (output `oidc_provider_arn`). Pass via a `data.aws_iam_openid_connect_provider` lookup so the caller does not hardcode the ARN."
  type        = string

  validation {
    condition     = can(regex("^arn:aws[^:]*:iam::[0-9]{12}:oidc-provider/.+$", var.oidc_provider_arn))
    error_message = "oidc_provider_arn must be an IAM OIDC provider ARN."
  }
}

variable "oidc_audience" {
  description = "OIDC `aud` claim value the token must carry. The downstream CI job (GitLab `id_tokens:` block, GitHub Actions `audience:` parameter, etc.) declares this audience so the runner gets a token the role accepts. Defaults to `sts.amazonaws.com`, the AWS-side canonical value for `AssumeRoleWithWebIdentity` — also the convention this module's `docs/development/engineering-standards.md` §2 already mandates, and the default `client_id_list` of the sibling `terraform-aws-bootstrap` module's `automation-iam`. IAM OIDC providers reject any JWT whose `aud` isn't on their `client_id_list`, so the two must agree; override only when pairing with a non-standard IAM OIDC provider."
  type        = string
  default     = "sts.amazonaws.com"
}

variable "oidc_issuer_host" {
  description = "Hostname of the OIDC issuer, used as the prefix on the `aud` / `sub` condition keys (e.g. `gitlab.com:aud`). Defaults to `gitlab.com`. For GitHub Actions set `token.actions.githubusercontent.com`; for self-managed GitLab, your instance host."
  type        = string
  default     = "gitlab.com"

  validation {
    condition     = can(regex("^[a-z0-9.-]+$", var.oidc_issuer_host))
    error_message = "oidc_issuer_host must be a DNS hostname."
  }
}

variable "ci_subject_filters" {
  description = "List of OIDC `sub` claim patterns the role accepts (GitLab or GitHub Actions). Wildcards (`*`) are matched with `StringLike`. The canonical scope for a release signer is one tag-pipeline pattern per consuming project — GitLab: `project_path:phpboyscout/go-tool-base:ref_type:tag:ref:v*`; GitHub: `repo:phpboyscout/go-tool-base:ref:refs/tags/v*` — allowing tag pipelines for any `v*` ref while rejecting branch/MR/PR pipelines. Pair with the matching `oidc_issuer_host` and `oidc_provider_arn`. Must be non-empty."
  type        = list(string)

  validation {
    condition     = length(var.ci_subject_filters) > 0
    error_message = "ci_subject_filters must contain at least one pattern; an empty list would trust every token from the issuer."
  }

  validation {
    condition = alltrue([
      for s in var.ci_subject_filters : (
        can(regex("^project_path:[a-z0-9_./-]+:ref_type:(branch|tag):ref:[^[:space:]]+$", s)) ||
        can(regex("^repo:[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+:[^[:space:]]+$", s))
      )
    ])
    error_message = "ci_subject_filters entries must match GitLab's OIDC `sub` format (project_path:<group/repo>:ref_type:(branch|tag):ref:<pattern>) or GitHub's (repo:<owner>/<repo>:<claim>, e.g. repo:acme/tool:ref:refs/tags/v*)."
  }
}

variable "key_administrator_arns" {
  description = "Principal ARNs that may administer the key. Only these and `automation_role_arn` may disable it or schedule its deletion. Typically the operator role from `terraform-aws-security-baseline` plus the AWS account root. Used for break-glass; not used in normal operation. The signer role is intentionally NOT an administrator."
  type        = list(string)

  validation {
    condition     = length(var.key_administrator_arns) > 0
    error_message = "key_administrator_arns must contain at least one principal so the key remains administrable."
  }

  validation {
    condition = alltrue([
      for arn in var.key_administrator_arns : can(regex("^arn:aws[^:]*:iam::[0-9]{12}:(root|role/.+|user/.+)$", arn))
    ])
    error_message = "key_administrator_arns entries must be IAM root / role / user ARNs."
  }
}

variable "automation_role_arn" {
  description = "ARN of the IAM role the infra apply pipeline assumes. Granted the KMS permissions needed to *manage* the key resource via Terraform (Describe, Get, List, Tag, Put-policy, schedule deletion). Deliberately NOT granted `kms:Sign` — a compromise of the apply role must not let an attacker mint signatures."
  type        = string

  validation {
    condition     = can(regex("^arn:aws[^:]*:iam::[0-9]{12}:role/.+$", var.automation_role_arn))
    error_message = "automation_role_arn must be an IAM role ARN."
  }
}

variable "mint_principal_arns" {
  description = "IAM role ARNs exempted from DenySignExceptSigner so a human can mint the key's OpenPGP identity, whose self-signature needs kms:Sign. Each is granted Sign, GetPublicKey and DescribeKey, and denied Sign except for a DIGEST with RSASSA_PKCS1_V1_5_SHA_256. That shape is also the release-signing path, so a mint principal can sign anything the signer role can. Meant for one ceremony role whose trust admits a single person (infra spec 0032); RSA keys only."
  type        = list(string)
  default     = []
  nullable    = false

  validation {
    condition = alltrue([
      for arn in var.mint_principal_arns : can(regex("^arn:aws[^:]*:iam::[0-9]{12}:role/[^*?]+$", arn))
    ])
    error_message = "mint_principal_arns entries must be IAM role ARNs, with no wildcards: role/* would exempt every role in the account."
  }
}

variable "overlap_signer" {
  description = "A second CI signer role that may sign with this key until `expires_at`, for a rotation overlap (infra spec 0035). `role_arn` is the signer role of another instance of this module, and `expires_at` an RFC 3339 time ending in `Z`. The role is granted Sign, GetPublicKey and DescribeKey, can sign anything this key's own signer can, and is denied Sign from `expires_at`. Remove it before that role is destroyed. A role in another account also needs its own IAM policy, which this module doesn't attach."
  type = object({
    role_arn   = string
    expires_at = string
  })
  default = null

  validation {
    condition     = var.overlap_signer == null ? true : can(regex("^arn:aws[^:]*:iam::[0-9]{12}:role/[^*?]+$", var.overlap_signer.role_arn))
    error_message = "overlap_signer.role_arn must be one exact IAM role ARN, with no wildcards."
  }

  validation {
    condition     = var.overlap_signer == null ? true : can(regex("Z$", var.overlap_signer.expires_at)) && can(timecmp(var.overlap_signer.expires_at, var.overlap_signer.expires_at))
    error_message = "overlap_signer.expires_at must be an RFC 3339 time ending in Z, such as 2027-01-31T00:00:00Z."
  }
}

variable "tags" {
  description = "Tags to apply to every taggable resource. Merged with `Component = \"signing-kms\"` per the module-repo convention. Cross-cutting tags (Project, ManagedBy, Repository) come from the consuming stack's provider `default_tags`."
  type        = map(string)
  default     = {}
}
