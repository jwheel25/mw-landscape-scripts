# State lives in this repo as an *encrypted* file — committing it plain
# would put real secret values (e.g. TENABLE_LINKING_KEY, once substituted
# into a script's code) into git history permanently, since Terraform state
# always stores attribute values in plaintext regardless of any sensitivity
# marking. tools/encrypt_state.py decrypts terraform/state/<environment>.tfstate.enc
# into the path below before init/apply, and re-encrypts it back after —
# see that script and the workflow steps in .github/workflows/*.yml.
#
# The actual local file path is supplied at `terraform init` time via
# -backend-config, since it differs per environment:
#   terraform init -backend-config="path=../<environment>.tfstate.plain"
#
# <environment>.tfstate.plain is gitignored — it only exists transiently on
# the runner between decrypt and re-encrypt.
terraform {
  backend "local" {}
}
