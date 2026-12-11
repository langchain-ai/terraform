# OCP "cluster" module — see variables.tf for why this looks different from
# azure/infra/modules/k8s-cluster's azurerm_kubernetes_cluster resource.
#
# One null_resource drives the whole bootstrap over SSH so a single `terraform apply`
# (of this module) takes a bare host VM to a running SNO cluster with a local kubeconfig —
# no manual "ssh in and run scripts by hand" step. Root-module sequencing note: because
# this module's output is a kubeconfig *file* (not a resource attribute the way AKS's
# kube_config is), the k8s-bootstrap module and any kubernetes/helm resources that read
# that file need a second `terraform apply` after this module completes — Terraform
# providers are configured before any resource in the same apply runs, so a
# provider can't consume a file this module is still in the process of writing.
# See ../../../QUICK_REFERENCE.md for the exact two-apply sequence.

terraform {
  required_providers {
    null = {
      source  = "hashicorp/null"
      version = "~> 3.0"
    }
    local = {
      source  = "hashicorp/local"
      version = "~> 2.0"
    }
  }
}

# Private key as a local file with restricted permissions — required because the
# local-exec step below shells out to `scp`, which needs a key file, not a string.
# local_sensitive_file (not local_file) so the key material never lands in the
# .tfstate diff in the CLI's plan output.
resource "local_sensitive_file" "ssh_key" {
  # trimspace + re-add exactly one trailing newline: OpenSSH's key parser rejects a
  # private key file with no trailing newline after the "-----END...-----" footer,
  # and shell command substitution ($(cat ...)), the common way to populate
  # TF_VAR_ssh_private_key, silently strips it — observed scp failing with "Load
  # key ...: invalid format" as a direct result. Normalizing here means it works
  # regardless of how the caller happened to export the variable.
  content         = "${trimspace(var.ssh_private_key)}\n"
  filename        = "${path.module}/.ssh_key"
  file_permission = "0600"
}

resource "null_resource" "sno_bootstrap" {
  triggers = {
    host         = var.host_public_ip
    cluster_name = var.cluster_name
    base_domain  = var.base_domain
    # Only the host bootstrap scripts (00-05-*.sh) this resource runs. infra/scripts/
    # also holds the local task-runner helpers (status.sh, terraform.sh, _common.sh,
    # ...); hashing those would re-run the whole SSH bootstrap on the next apply
    # whenever one of them is edited.
    scripts_hash = sha1(join("", [for f in fileset(local.scripts_path, "0[0-5]-*.sh") : filesha1("${local.scripts_path}/${f}")]))
  }

  connection {
    type        = "ssh"
    host        = var.host_public_ip
    user        = var.admin_username
    private_key = var.ssh_private_key
    timeout     = "10m" # host may still be finishing cloud-init right after azure-host apply
  }

  # A trailing-slash source in the file provisioner copies CONTENTS into the
  # destination, but doesn't create the destination directory itself — it has to
  # already exist, or the upload ends up creating "scripts" as a plain file instead
  # of a directory (observed directly: "chmod: cannot access '.../scripts/*.sh':
  # Not a directory").
  provisioner "remote-exec" {
    inline = ["mkdir -p /home/${var.admin_username}/scripts"]
  }

  # Upload the shared install scripts (infra/scripts/00-05-*.sh).
  provisioner "file" {
    source      = "${local.scripts_path}/"
    destination = "/home/${var.admin_username}/scripts"
  }

  # Pull secret goes to the host as its own file, not baked into a script argument,
  # so it never appears in `ps`/shell history on the host.
  provisioner "file" {
    content     = var.pull_secret
    destination = "/home/${var.admin_username}/scripts/pull-secret.json"
  }

  # remote-exec has no `environment` argument (that's local-exec only) — export
  # the values inline instead. All lines here run as one assembled remote script,
  # so the exports are visible to every subsequent line. This assembled script runs
  # via /bin/sh (dash on Ubuntu, not bash) regardless of any shebang, so no `-o
  # pipefail` here (bash-only, and unused anyway — no pipes in this inline sequence).
  # The individual *.sh files invoked below each have their own #!/usr/bin/env bash
  # shebang and DO run under bash, since they're executed as files, not sourced.
  provisioner "remote-exec" {
    inline = [
      "set -eu",
      "export CLUSTER_NAME='${var.cluster_name}'",
      "export BASE_DOMAIN='${var.base_domain}'",
      "export BOOTSTRAP_TIMEOUT='${var.bootstrap_timeout}'",
      # Space-separated "name,ip,mac" triples — no jq on the host, so this stays
      # parseable with plain `read -ra`/`IFS=,` in the scripts rather than JSON.
      # guest_nodes[0] is always the rendezvous host; each script derives that
      # itself from the first entry rather than this module exporting a
      # separate RENDEZVOUS_IP, so there's exactly one source of ordering truth.
      "export GUEST_NODES='${join(" ", [for n in var.guest_nodes : "${n.name},${n.ip},${n.mac}"])}'",
      "export BRIDGE_NETWORK_CIDR='${var.bridge_network_cidr}'",
      # Floating API/Ingress VIPs — see variables.tf's api_vip/ingress_vip comment
      # for why external/API access no longer targets guest_nodes[0] directly.
      "export API_VIP='${var.api_vip}'",
      "export INGRESS_VIP='${var.ingress_vip}'",
      "chmod +x /home/${var.admin_username}/scripts/*.sh",
      "/home/${var.admin_username}/scripts/00-check-prereqs.sh",
      "/home/${var.admin_username}/scripts/01-setup-kvm.sh",
      "/home/${var.admin_username}/scripts/02-install-ocp-tools.sh",
      "/home/${var.admin_username}/scripts/03-generate-sno-iso.sh",
      "/home/${var.admin_username}/scripts/04-deploy-sno.sh",
      "/home/${var.admin_username}/scripts/05-post-install.sh",
    ]
  }

  depends_on = [local_sensitive_file.ssh_key]
}

# Pull the kubeconfig + kubeadmin-password 05-post-install.sh staged under
# ~/scripts/ back to this machine. kubeconfig feeds the root module's kubernetes/helm
# providers on the *next* `terraform apply`; kubeadmin-password is only for a human
# logging into the web console (oc/kubectl already work off the kubeconfig alone).
resource "null_resource" "fetch_kubeconfig" {
  triggers = {
    bootstrap_id = null_resource.sno_bootstrap.id
  }

  provisioner "local-exec" {
    command = <<-EOT
      set -euo pipefail
      mkdir -p "$(dirname "${local.kubeconfig_output_path}")"
      scp -i "${local_sensitive_file.ssh_key.filename}" \
        -o StrictHostKeyChecking=accept-new \
        "${var.admin_username}@${var.host_public_ip}:/home/${var.admin_username}/scripts/kubeconfig" \
        "${local.kubeconfig_output_path}"
      chmod 600 "${local.kubeconfig_output_path}"

      scp -i "${local_sensitive_file.ssh_key.filename}" \
        -o StrictHostKeyChecking=accept-new \
        "${var.admin_username}@${var.host_public_ip}:/home/${var.admin_username}/scripts/kubeadmin-password" \
        "${local.kubeadmin_password_output_path}"
      chmod 600 "${local.kubeadmin_password_output_path}"
    EOT
  }

  depends_on = [null_resource.sno_bootstrap]
}

# Read back for the output below — depends_on forces this to be read at apply time
# (after the scp above writes it), not during the initial plan when it doesn't exist yet.
data "local_file" "kubeadmin_password" {
  filename   = local.kubeadmin_password_output_path
  depends_on = [null_resource.fetch_kubeconfig]
}
