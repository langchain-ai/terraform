# State holds every generated credential (install/secrets.tf): treat the file as a secret, keep it out of
# git and back it up beside the install's .secrets.env and the box's data (OPERATE.md, Keeping its data). Each
# install is a workspace of its own name, kept in terraform.tfstate.d/<name>/ (lib/common.sh). To move it,
# replace this block and run `terraform init -migrate-state`.
terraform {
  backend "local" {
    path = "terraform.tfstate"
  }
}
