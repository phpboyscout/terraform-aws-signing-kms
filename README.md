# terraform-aws-signing-kms

> ⚠️ Pre-1.0. API will move. Pin to a tag, not a branch.

Reusable [OpenTofu](https://opentofu.org/) / Terraform module that
provisions an AWS KMS asymmetric signing key plus an IAM role
assumable from an external OIDC IDP (default: GitLab.com). Built for
release-binary signing chains where:

- The private key never leaves AWS KMS.
- No long-lived credential can sign: only the CI job whose OIDC `sub`
  claim matches a caller-supplied pattern. The key policy denies signing
  to every other principal, the account root included. There are two
  exceptions, both opt-in:
  - For a human key ceremony, a role named in `mint_principal_arns` may
    also sign, held to a `DIGEST` with `RSASSA_PKCS1_V1_5_SHA_256`. That
    is the shape minting the key's OpenPGP identity needs, and it is the
    release-signing path too, so the role can sign anything the CI signer
    can. Leave it empty and no human can sign.
  - For a rotation overlap, the CI signer role named in `overlap_signer`
    may also sign anything, until the end time given with it.
- The apply role that manages the infrastructure cannot sign directly.
  It is the one principal allowed to change the key policy, because
  OpenTofu manages that policy, so a compromise able to act as the apply
  role reaches as far as a policy change can, signing included. Protect
  the apply runner accordingly.

Sibling to
[`terraform-aws-bootstrap`](https://gitlab.com/phpboyscout/terraform-aws-bootstrap)
(state backend + OIDC IDP + automation role) and
[`terraform-aws-security-baseline`](https://gitlab.com/phpboyscout/terraform-aws-security-baseline)
(account hardening, operator role, alerts). This module composes
**after** those two: it consumes the OIDC IDP they registered and
delegates `KeyAdministrator` to the operator role they minted.

## What's in scope

- One asymmetric KMS key (default `RSA_4096`, `SIGN_VERIFY`) with a
  stable alias and a 30-day deletion window.
- One IAM role whose trust policy is scoped via `StringLike` to a list
  of OIDC `sub` patterns (GitLab or GitHub Actions; e.g.
  `project_path:phpboyscout/go-tool-base:ref_type:tag:ref:v*`).
- A key policy that names four principal classes — account root,
  administrators, automation, signer — and grants each exactly what
  it needs, plus three Deny statements: only the signer role may sign,
  only the automation role may change the key policy, and only it and
  the administrators may disable or delete the key. Naming roles
  in `mint_principal_arns` adds mint principals, and two more Denies that
  hold them to the mint's signing shape. Setting `overlap_signer` adds a
  second CI signer, and one more Deny that ends it on a date. The signer
  role has no attached IAM policy; the key policy is the single source
  of permission grants.

## What's out of scope

- **The OIDC IDP itself.** `terraform-aws-bootstrap` registers it; this
  module references its ARN.
- **The Web Key Directory.** Cross-platform release verification needs
  an external trust anchor (e.g. WKD on Cloudflare Pages) administered
  independently of AWS. Provisioning it here would collapse that
  separation.
- **The signing shim.** GoReleaser's `signs:` block shells out to a
  script the caller writes (`scripts/sign-release.sh`). The shim
  abstracts whether the key lives in KMS, on a YubiKey, or in a local
  GPG keyring; the consumer owns it.
- **Key rotation orchestration.** Rotate by minting a second module
  instance (`<name>-v2`), dual-signing during the support window, then
  deleting the v1 module instance. The module is intentionally
  immutable for the `key_spec` and `name` inputs.

## Usage

```hcl
data "aws_iam_openid_connect_provider" "gitlab" {
  url = "https://gitlab.com"
}

module "signing_kms" {
  source  = "gitlab.com/phpboyscout/signing-kms/aws"
  version = "0.1.0"

  name        = "gtb-release-signing-v1"
  description = "go-tool-base release binary signing (Phase 2)"

  oidc_provider_arn = data.aws_iam_openid_connect_provider.gitlab.arn

  ci_subject_filters = [
    "project_path:phpboyscout/go-tool-base:ref_type:tag:ref:v*",
  ]

  key_administrator_arns = [
    module.security_baseline.operator_role_arn,
    "arn:aws:iam::${var.account_id}:root",
  ]
  automation_role_arn = data.aws_iam_role.automation.arn
}

output "signer_role_arn" {
  value = module.signing_kms.signer_role_arn
}

output "signing_key_alias" {
  value = module.signing_kms.key_alias_name
}
```

The consuming `.gitlab-ci.yml` then wires the role + key into the
release job:

```yaml
goreleaser:
  rules:
    - if: '$CI_COMMIT_TAG =~ /^v\d+\.\d+\.\d+$/'
  id_tokens:
    AWS_WEB_IDENTITY_TOKEN:
      # Must equal var.oidc_audience (default: sts.amazonaws.com) AND
      # be on the IAM OIDC provider's client_id_list. See the
      # module's docs/development/engineering-standards.md §2.
      aud: sts.amazonaws.com
  variables:
    AWS_REGION: eu-west-2
    AWS_ROLE_ARN: ${SIGNER_ROLE_ARN}
    AWS_WEB_IDENTITY_TOKEN_FILE: /tmp/aws-token
    GTB_SIGNING_KEY: ${SIGNING_KEY_ALIAS}
  before_script:
    - echo "$AWS_WEB_IDENTITY_TOKEN" > /tmp/aws-token
  script:
    - goreleaser release --clean
```

### GitHub Actions

The module is forge-agnostic (GitHub `sub` support since v0.1.2): point it
at the GitHub OIDC provider, set the issuer host, and use GitHub's `sub`
claim format.

```hcl
data "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
}

module "signing_kms" {
  source  = "gitlab.com/phpboyscout/signing-kms/aws"
  version = "0.1.2"

  name              = "gtb-release-signing-v1"
  oidc_provider_arn = data.aws_iam_openid_connect_provider.github.arn
  oidc_issuer_host  = "token.actions.githubusercontent.com"

  ci_subject_filters = [
    "repo:phpboyscout/go-tool-base:ref:refs/tags/v*",
  ]

  key_administrator_arns = [/* ... */]
  automation_role_arn    = data.aws_iam_role.automation.arn
}
```

The release workflow federates in with the official action (`aud` defaults
to `sts.amazonaws.com`, matching `oidc_audience`):

```yaml
permissions:
  id-token: write
  contents: write
jobs:
  release:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: aws-actions/configure-aws-credentials@v4
        with:
          role-to-assume: ${{ secrets.SIGNER_ROLE_ARN }}
          aws-region: eu-west-2
          audience: sts.amazonaws.com
      - run: goreleaser release --clean
```

## Design

See [docs/development/specs/2026-06-01-signing-kms-v0.1.md](docs/development/specs/2026-06-01-signing-kms-v0.1.md)
for the full design record. The headline decisions:

- **Key spec**: `SIGN_VERIFY`, defaulting to `RSA_4096`. Choose by what
  verifies the signature — `RSA_4096` for OpenPGP (go-crypto cannot drive
  OpenPGP-Ed25519 from an opaque KMS signer),
  `ECC_NIST_EDWARDS25519` for minisign artefact signatures, which is what
  the Rust consumers speak and the preferred spec for new artefact keys,
  and `ECC_NIST_P256` for container image signatures, because some image
  verifiers accept ECDSA keys only.
  Ed25519 became available for asymmetric signing at the KMS
  Edwards-curve GA; the original design record predates that.
- **Signing algorithm**: caller's choice at sign time — the key
  policy does not restrict `kms:SigningAlgorithm`. OpenPGP packet
  encoding prefers `RSASSA_PKCS1_V1_5_SHA_256`; non-OpenPGP envelopes
  may prefer PSS.
- **OIDC subject scope**: caller passes the full `StringLike` patterns
  for `<issuer>:sub`. The canonical scope is one tag-pipeline pattern
  per consuming project; MR and branch pipelines are deliberately
  excluded.
- **Permission split**: signer (Sign / GetPublicKey / DescribeKey),
  administrators (an explicit list of lifecycle actions, without Sign,
  GetPublicKey or PutKeyPolicy), automation (manage as a Terraform
  resource — including PutKeyPolicy — but not Sign).
- **Deny statements**: `DenySignExceptSigner` and
  `DenyPutKeyPolicyExceptAutomation` deny those two actions to every
  principal but the named role, whatever any IAM policy in the account
  allows. The two opt-in exceptions below join the signer role in the
  first, and only there. They match on `aws:PrincipalArn`, so they hold for the account
  root too.
- **Key destruction**: `DenyKeyDestructionExceptAdministrators` denies
  `DisableKey` and `ScheduleKeyDeletion` to everyone but
  `key_administrator_arns` and `automation_role_arn`, administrators of the
  AWS account included. Anyone IAM allows may still re-enable the key or
  cancel its deletion.
- **Mint exemption** (`mint_principal_arns`, empty by default): the roles
  named there are excepted from `DenySignExceptSigner` and allowed `Sign`,
  but two more Denies hold them to a `DIGEST` with
  `RSASSA_PKCS1_V1_5_SHA_256`, the shape minting needs. The Denies limit
  the shape of the call, not what is signed: release signing uses the same
  shape, so a mint principal can sign anything the signer role can. The
  exemption is for a human key ceremony: one role whose trust admits one
  person, used for minutes at a time. The narrowing lives in Denies
  because the root's `kms:*` delegates to IAM, so an Allow's conditions
  could be bypassed by the role's own IAM policy.
- **Overlap signer** (`overlap_signer`, null by default): the role named
  there is excepted from `DenySignExceptSigner` and allowed the signer's
  three actions until `expires_at`. `DenyOverlapSignAfterExpiry` then denies
  it `Sign`, whatever any IAM policy allows. See "Rotation overlap".
- **No attached IAM policy on the signer role**. The key policy is the
  single source of grants. Avoids key-policy / role-policy drift.

## Rotation overlap

Rotating a key means signing with both for a while. The project's CI keeps
its one role, the old key's signer, and the new key's instance grants it:

```hcl
module "signing_v2" {
  # ...
  overlap_signer = {
    role_arn   = module.signing_v1.signer_role_arn
    expires_at = "2027-01-31T00:00:00Z"
  }
}
```

Close the overlap in this order, with the first step done before
`expires_at`:

1. Set the project's signer role to the new key's own (`signer_role_arn`),
   and cut a release.
2. Remove the `overlap_signer` block and apply.
3. Retire the old key's instance. Don't destroy its role first: KMS requires
   the principals in a key policy to exist, so a policy still naming it may
   be refused the next time it's written.

A project still signing with the old role at `expires_at` fails its next
release. Moving the time later and applying extends the overlap; removing the
block ends it early. While an expired block is still set, every plan warns.
There is one overlap signer per key. It can't be the key's own signer, the
automation role, a mint principal or a key administrator.

A role in another account needs its own IAM policy as well, which this module
doesn't attach.

## Break-glass

The account root keeps `kms:*`, so the key can never be orphaned, but the
Deny statements bind the root as well. Recovery goes through the
automation role:

- **Changing the key policy** is done by the automation role, through a
  reviewed plan and apply. Nobody else can, including the account root.
- **Disabling or deleting the key** is done by `key_administrator_arns` or the
  automation role. The account root can't, unless you list it there.
- **Applying this module** must therefore run as the automation role. KMS
  refuses a policy that would stop its caller changing it again, so an
  apply under any other role fails rather than locking anyone out.
- **If the automation role is deleted**, recreate it with the same name and
  path. The Deny statements compare `aws:PrincipalArn` as a string, so the
  recreated role is excepted again and can apply.
- **Signing** stays with the signer role. Recreating it under the same name
  restores signing the same way.
- **Minting the key's OpenPGP identity** signs the cert with the key, so
  whoever mints needs `kms:Sign`. Name a ceremony role in
  `mint_principal_arns` and mint through it. Like the other Denies, the
  exemption matches the role's ARN, so a role recreated under that name is
  exempted too.

Administrators can still disable the key, cancel or schedule its deletion,
and manage aliases and tags without going through the automation role.

The `terraform` row under Requirements is a floor: the oldest version the
module supports, raised by hand only when the module uses a newer feature. The
pin in `.opentofu-version` is what CI tests on. In a `.tf` file, OpenTofu 1.12
and later treat `required_version` as a statement, not a gate
([opentofu#3347](https://github.com/opentofu/opentofu/issues/3347)).

<!-- BEGIN_TF_DOCS -->
## Requirements

| Name | Version |
| ---- | ------- |
| <a name="requirement_terraform"></a> [terraform](#requirement\_terraform) | >= 1.5.0 |
| <a name="requirement_aws"></a> [aws](#requirement\_aws) | ~> 6.0 |

## Providers

| Name | Version |
| ---- | ------- |
| <a name="provider_aws"></a> [aws](#provider\_aws) | ~> 6.0 |

## Resources

| Name | Type |
| ---- | ---- |
| [aws_iam_role.signer](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_kms_alias.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/kms_alias) | resource |
| [aws_kms_key.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/kms_key) | resource |

## Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| <a name="input_automation_role_arn"></a> [automation\_role\_arn](#input\_automation\_role\_arn) | ARN of the IAM role the infra apply pipeline assumes. Granted the KMS permissions needed to *manage* the key resource via Terraform (Describe, Get, List, Tag, Put-policy, schedule deletion). Deliberately NOT granted `kms:Sign` — a compromise of the apply role must not let an attacker mint signatures. | `string` | n/a | yes |
| <a name="input_ci_subject_filters"></a> [ci\_subject\_filters](#input\_ci\_subject\_filters) | List of OIDC `sub` claim patterns the role accepts (GitLab or GitHub Actions). Wildcards (`*`) are matched with `StringLike`. The canonical scope for a release signer is one tag-pipeline pattern per consuming project — GitLab: `project_path:phpboyscout/go-tool-base:ref_type:tag:ref:v*`; GitHub: `repo:phpboyscout/go-tool-base:ref:refs/tags/v*` — allowing tag pipelines for any `v*` ref while rejecting branch/MR/PR pipelines. Pair with the matching `oidc_issuer_host` and `oidc_provider_arn`. Must be non-empty. | `list(string)` | n/a | yes |
| <a name="input_deletion_window_in_days"></a> [deletion\_window\_in\_days](#input\_deletion\_window\_in\_days) | Number of days AWS KMS waits between schedule-deletion and actual deletion. Range 7-30. Defaults to the maximum (30) — for a signing key, the longest possible recovery window is the safest default. | `number` | `30` | no |
| <a name="input_description"></a> [description](#input\_description) | Human-readable description applied to the KMS key. Shown in the AWS console and in CloudTrail events; useful for auditors. Defaults to a generic string referencing the key's purpose. | `string` | `"Release-binary signing key"` | no |
| <a name="input_key_administrator_arns"></a> [key\_administrator\_arns](#input\_key\_administrator\_arns) | Principal ARNs that may administer the key. Only these and `automation_role_arn` may disable it or schedule its deletion. Typically the operator role from `terraform-aws-security-baseline` plus the AWS account root. Used for break-glass; not used in normal operation. The signer role is intentionally NOT an administrator. | `list(string)` | n/a | yes |
| <a name="input_key_spec"></a> [key\_spec](#input\_key\_spec) | KMS asymmetric key spec. Must be a SIGN\_VERIFY-capable spec.<br/><br/>Pick by what verifies the signature, not by preference:<br/><br/>- `RSA_4096` (default) — for **OpenPGP** signing, such as a<br/>  `checksums.txt.sig` consumed by a gtb-derived tool. OpenPGP is<br/>  RSA-only here for a concrete reason: go-crypto's OpenPGP Ed25519<br/>  branch requires a concrete private key and offers no crypto.Signer<br/>  fall-through, so it cannot be driven by an opaque KMS signer at all.<br/>- `ECC_NIST_EDWARDS25519` — for **minisign** artefact signing, which<br/>  is what the Rust consumers (cargo-binstall, rtb-update) speak.<br/>  Preferred for new artefact-signing keys. The signer hashes the<br/>  artefact with BLAKE2b-512 and KMS signs the 64-byte digest, so the<br/>  Sign API's 4096-byte message cap never binds and HSM custody is<br/>  identical to the RSA key's.<br/>- `ECC_NIST_P256` — for **container image** signing in the cosign<br/>  formats (sigillum spec 0005). P-256 rather than Ed25519 because some<br/>  image verifiers, such as Argo CD Image Updater, accept ECDSA keys<br/>  only. Sign with `ECDSA_SHA_256` over a SHA-256 digest.<br/>- `ECC_NIST_P384` / `P521` — accepted for callers with their own<br/>  envelope format; nothing in this estate uses them.<br/><br/>Ed25519 IS available for asymmetric signing — earlier versions of this<br/>module asserted otherwise, which stopped being true at the KMS<br/>Edwards-curve GA.<br/><br/>WARNING: this value is ForceNew. Changing it on an existing key<br/>**destroys and recreates the key**, losing the private half and with it<br/>the ability to verify anything it signed. Rotate by minting a new key<br/>(see the module's `enable_key_rotation` note), never by editing this. | `string` | `"RSA_4096"` | no |
| <a name="input_mint_principal_arns"></a> [mint\_principal\_arns](#input\_mint\_principal\_arns) | IAM role ARNs exempted from DenySignExceptSigner so a human can mint the key's OpenPGP identity, whose self-signature needs kms:Sign. Each is granted Sign, GetPublicKey and DescribeKey, and denied Sign except for a DIGEST with RSASSA\_PKCS1\_V1\_5\_SHA\_256. That shape is also the release-signing path, so a mint principal can sign anything the signer role can. Meant for one ceremony role whose trust admits a single person (infra spec 0032); RSA keys only. | `list(string)` | `[]` | no |
| <a name="input_name"></a> [name](#input\_name) | Short kebab-case identifier for this signing key. Used to derive the IAM role name (`<name>-signer`) and the KMS alias (`alias/<name>`). Pick something descriptive that survives key rotation — e.g. `gtb-release-signing-v1` rather than `gtb-release-signing`. | `string` | n/a | yes |
| <a name="input_oidc_audience"></a> [oidc\_audience](#input\_oidc\_audience) | OIDC `aud` claim value the token must carry. The downstream CI job (GitLab `id_tokens:` block, GitHub Actions `audience:` parameter, etc.) declares this audience so the runner gets a token the role accepts. Defaults to `sts.amazonaws.com`, the AWS-side canonical value for `AssumeRoleWithWebIdentity` — also the convention this module's `docs/development/engineering-standards.md` §2 already mandates, and the default `client_id_list` of the sibling `terraform-aws-bootstrap` module's `automation-iam`. IAM OIDC providers reject any JWT whose `aud` isn't on their `client_id_list`, so the two must agree; override only when pairing with a non-standard IAM OIDC provider. | `string` | `"sts.amazonaws.com"` | no |
| <a name="input_oidc_issuer_host"></a> [oidc\_issuer\_host](#input\_oidc\_issuer\_host) | Hostname of the OIDC issuer, used as the prefix on the `aud` / `sub` condition keys (e.g. `gitlab.com:aud`). Defaults to `gitlab.com`. For GitHub Actions set `token.actions.githubusercontent.com`; for self-managed GitLab, your instance host. | `string` | `"gitlab.com"` | no |
| <a name="input_oidc_provider_arn"></a> [oidc\_provider\_arn](#input\_oidc\_provider\_arn) | ARN of the IAM OIDC identity provider whose tokens this role trusts. Typically the GitLab OIDC IDP provisioned by `terraform-aws-bootstrap` (output `oidc_provider_arn`). Pass via a `data.aws_iam_openid_connect_provider` lookup so the caller does not hardcode the ARN. | `string` | n/a | yes |
| <a name="input_overlap_signer"></a> [overlap\_signer](#input\_overlap\_signer) | A second CI signer role that may sign with this key until `expires_at`, for a rotation overlap (infra spec 0035). `role_arn` is the signer role of another instance of this module, and `expires_at` an RFC 3339 time ending in `Z`. The role is granted Sign, GetPublicKey and DescribeKey, can sign anything this key's own signer can, and is denied Sign from `expires_at`. Remove it before that role is destroyed. A role in another account also needs its own IAM policy, which this module doesn't attach. | <pre>object({<br/>    role_arn   = string<br/>    expires_at = string<br/>  })</pre> | `null` | no |
| <a name="input_tags"></a> [tags](#input\_tags) | Tags to apply to every taggable resource. Merged with `Component = "signing-kms"` per the module-repo convention. Cross-cutting tags (Project, ManagedBy, Repository) come from the consuming stack's provider `default_tags`. | `map(string)` | `{}` | no |

## Outputs

| Name | Description |
| ---- | ----------- |
| <a name="output_key_alias_arn"></a> [key\_alias\_arn](#output\_key\_alias\_arn) | ARN of the KMS alias resource. Rarely needed directly; useful for IAM policies that allow alias-based access (a pattern this module does not adopt but downstream callers might). |
| <a name="output_key_alias_name"></a> [key\_alias\_name](#output\_key\_alias\_name) | Full KMS alias (e.g. `alias/<name>`). Pass to `aws kms sign --key-id` and into the signing shim script's `--key-id` argument. Survives key rotation: when v2 is minted the alias is repointed in a separate apply. |
| <a name="output_key_arn"></a> [key\_arn](#output\_key\_arn) | Full KMS key ARN. Use in IAM policy `Resource` blocks when an attached resource policy needs to reference this specific key. Run-time signers should still prefer `key_alias_name`. |
| <a name="output_key_id"></a> [key\_id](#output\_key\_id) | Bare KMS key ID. Prefer `key_alias_name` for run-time references — the alias survives key rotation. |
| <a name="output_signer_role_arn"></a> [signer\_role\_arn](#output\_signer\_role\_arn) | ARN of the signer IAM role. Set this as `AWS_ROLE_ARN` in the consuming `.gitlab-ci.yml`'s goreleaser job. The job must also declare `id_tokens:` with `aud = var.oidc_audience`. |
| <a name="output_signer_role_name"></a> [signer\_role\_name](#output\_signer\_role\_name) | Bare name of the signer IAM role. Useful for diagnostic CLI calls (`aws iam get-role --role-name ...`); production wiring should use `signer_role_arn`. |
<!-- END_TF_DOCS -->

## License

MIT — see [LICENSE](./LICENSE).
