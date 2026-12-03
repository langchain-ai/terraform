# What make up writes into the install's var.host (infra/variables.tf).
output "host" {
  value = {
    address = aws_eip.this.public_ip
    user    = "ubuntu"
    # The instance whose console holds its host key: make up reads the key once a new instance is made.
    id = aws_instance.this.id
    # Nitro names NVMe devices in attach order, not by the name asked for: the volume's id is in the
    # device's by-id link.
    data_devices = ["/dev/disk/by-id/*${replace(aws_ebs_volume.data.id, "-", "")}*"]
    # The volume as it is: the next plan never asks for less (box/disks.tf).
    data_disk_gi = aws_ebs_volume.data.size
  }
  description = "The instance as the install reaches it: its fixed address, ssh user and id, where its data volume appears, and its size."
}

# The experiment's sender, while one is asked for: reached as the box is, and reaching the box on its
# private address.
output "sender" {
  value = var.request.sender_instance_type == "" ? null : {
    address     = aws_instance.sender[0].public_ip
    user        = "ubuntu"
    id          = aws_instance.sender[0].id
    box_address = aws_instance.this.private_ip
  }
  description = "The sender machine an experiment sends from, and the box's address as it sees it; null without one."
}

output "login_key" {
  value       = tls_private_key.login.private_key_openssh
  sensitive   = true
  description = "The ssh user's private key: make up writes it to the install's folder, mode 600."
}

output "instance_id" {
  value       = aws_instance.this.id
  description = "The instance, for the console and the AWS CLI."
}

output "instance_type" {
  value       = aws_instance.this.instance_type
  description = "The instance type, for the plan tests."
}

output "ssh_rules" {
  value       = keys(aws_vpc_security_group_ingress_rule.ssh)
  description = "The CIDRs ssh is open to."
}

output "web_rules" {
  value       = keys(aws_vpc_security_group_ingress_rule.web)
  description = "Each <port>-<cidr> LangSmith is open on."
}

output "data_volume_id" {
  value       = aws_ebs_volume.data.id
  description = "The data volume: the install finds its device by this id and mounts it."
}
