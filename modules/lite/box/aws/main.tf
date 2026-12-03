#------------------------------------------------------------------------------
# One EC2 instance for Lite: Ubuntu 24.04 LTS, one encrypted io2 data volume, a fixed public address, and a
# security group that admits ssh from the operator and HTTPS only when LangSmith is served on the address.
# k3s and everything on it are installed over ssh, so this root makes a machine and nothing more. Its own
# Terraform, applied by make up before the install's (infra/hosts.tf says why), from the install's
# host_request.
#------------------------------------------------------------------------------

# Canonical's account; the newest Ubuntu 24.04 image at the first apply. ignore_changes below keeps a
# newer image from replacing the instance, and its data, on a later apply.
data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"]

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-${var.request.arch}-server-*"]
  }
}

# A network of its own, unless subnet_id names one: a VPC, one public subnet in a zone that offers the
# instance type, an internet gateway and its route, all tagged and gone with make down. It used the region's
# default VPC, which an account may not have.
data "aws_ec2_instance_type_offerings" "zones" {
  count         = var.request.subnet_id == "" ? 1 : 0
  location_type = "availability-zone"

  filter {
    name   = "instance-type"
    values = [var.request.instance_type]
  }
}

resource "aws_vpc" "this" {
  count                = var.request.subnet_id == "" ? 1 : 0
  cidr_block           = "10.200.0.0/24"
  enable_dns_hostnames = true
  tags                 = { Name = var.request.name }
}

resource "aws_internet_gateway" "this" {
  count  = var.request.subnet_id == "" ? 1 : 0
  vpc_id = aws_vpc.this[0].id
  tags   = { Name = var.request.name }
}

resource "aws_subnet" "this" {
  count             = var.request.subnet_id == "" ? 1 : 0
  vpc_id            = aws_vpc.this[0].id
  cidr_block        = "10.200.0.0/24"
  availability_zone = sort(data.aws_ec2_instance_type_offerings.zones[0].locations)[0]
  tags              = { Name = var.request.name }

  lifecycle {
    ignore_changes = [availability_zone]
  }
}

resource "aws_route_table" "this" {
  count  = var.request.subnet_id == "" ? 1 : 0
  vpc_id = aws_vpc.this[0].id
  tags   = { Name = var.request.name }

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.this[0].id
  }
}

resource "aws_route_table_association" "this" {
  count          = var.request.subnet_id == "" ? 1 : 0
  subnet_id      = aws_subnet.this[0].id
  route_table_id = aws_route_table.this[0].id
}

data "aws_subnet" "given" {
  count = var.request.subnet_id != "" ? 1 : 0
  id    = var.request.subnet_id
}

locals {
  subnet = var.request.subnet_id != "" ? {
    id = data.aws_subnet.given[0].id, vpc_id = data.aws_subnet.given[0].vpc_id, zone = data.aws_subnet.given[0].availability_zone
    } : {
    id = aws_subnet.this[0].id, vpc_id = aws_vpc.this[0].id, zone = aws_subnet.this[0].availability_zone
  }
}

# The login key for the ssh user: make up keeps its private half in the install's folder (mode 600) and every
# ssh to the box uses it, so nothing is asked of the person. It asked for an ssh public key, which a laptop
# reaching its other machines through Tailscale SSH may not have.
resource "tls_private_key" "login" {
  algorithm = "ED25519"
}

resource "aws_key_pair" "this" {
  key_name   = var.request.name
  public_key = trimspace(tls_private_key.login.public_key_openssh)
}

resource "aws_security_group" "this" {
  name        = var.request.name
  description = "LangSmith Lite: ssh from the operator; HTTPS on the address when LangSmith is served on it"
  vpc_id      = local.subnet.vpc_id
  tags        = { Name = var.request.name }
}

resource "aws_vpc_security_group_ingress_rule" "ssh" {
  for_each          = toset(var.request.admin_cidrs)
  security_group_id = aws_security_group.this.id
  description       = "ssh"
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
}

resource "aws_vpc_security_group_ingress_rule" "web" {
  for_each = { for rule in flatten([for port in var.request.web_ports :
    [for cidr in port == 80 ? ["0.0.0.0/0"] : var.request.access_cidrs : { port = port, cidr = cidr }]
  ]) : "${rule.port}-${rule.cidr}" => rule }

  security_group_id = aws_security_group.this.id
  # EC2 takes letters, digits, spaces and ._-:/()#,@[]+=&;{}!$* only: an apostrophe refused the rule.
  description = "LangSmith over ${each.value.port == 443 ? "HTTPS" : "HTTP (redirected to HTTPS, and the ACME HTTP challenge)"}"
  cidr_ipv4   = each.value.cidr
  ip_protocol = "tcp"
  from_port   = each.value.port
  to_port     = each.value.port
}

# k3s's installer, the charts and the images come from the internet.
resource "aws_vpc_security_group_egress_rule" "all" {
  security_group_id = aws_security_group.this.id
  description       = "everything out"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

# The instance's network interface, made in the install's subnet and security group and tagged for it, then
# given to the launch. A launch that made its own interface needed ec2:RunInstances on any interface, untagged:
# given an existing one from another network, a launch skips the subnet and security group it would have been
# checked against, and lands wherever that interface is (Corridor, on terraform#591).
resource "aws_network_interface" "this" {
  subnet_id       = local.subnet.id
  security_groups = [aws_security_group.this.id]
  tags            = { Name = var.request.name }
}

resource "aws_instance" "this" {
  ami           = data.aws_ami.ubuntu.id
  instance_type = var.request.instance_type
  key_name      = aws_key_pair.this.key_name

  primary_network_interface {
    network_interface_id = aws_network_interface.this.id
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.request.system_disk_gi
    encrypted             = true
    delete_on_termination = true
    tags                  = { Name = "${var.request.name}-system" }
  }

  # No user data: the instance makes its own ssh host keys at first boot, and make up reads the public one from
  # its console (lib/console_key.py). A key made here and sent in user data reached anyone allowed to describe
  # the instance, AmazonEC2ReadOnlyAccess included, who could pass for the box to the first ssh.
  # Instance metadata only from the instance itself: one hop, so no pod reaches it.
  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  tags = { Name = var.request.name }

  # user_data: an instance made with a key in it keeps the key it booted with, pinned in make up's record,
  # rather than being stopped to drop it.
  lifecycle {
    ignore_changes = [ami, user_data]
  }
}

# A fixed address: a DNS record and the operator's ssh config outlive a stop and start.
resource "aws_eip" "this" {
  instance = aws_instance.this.id
  domain   = "vpc"
  tags     = { Name = var.request.name }
  # An address needs its VPC's gateway, and its own network's route: without them the association fails.
  depends_on = [aws_internet_gateway.this, aws_route_table_association.this]
}

# The stores use a separate io2 volume for sync latency (SIZING.md, The disk). Replacing
# the instance is not a data recovery procedure; replacing the volume or running make down deletes it.
resource "aws_ebs_volume" "data" {
  availability_zone = local.subnet.zone
  type              = "io2"
  iops              = var.request.data_disk_iops
  size              = var.request.data_disk_gi
  encrypted         = true
  tags              = { Name = "${var.request.name}-data", "langsmith-lite/data" = var.request.name }
}

resource "aws_volume_attachment" "data" {
  device_name = "/dev/sdf"
  volume_id   = aws_ebs_volume.data.id
  instance_id = aws_instance.this.id
  # Stop the instance before detaching, so the stores are not cut off mid-write.
  stop_instance_before_detaching = true
}

# Daily snapshots of the data volume: crash-consistent copies Postgres and RustFS recover from. They run
# as AWS's default DLM role, which an administrator makes once an account (OPERATE.md, Permissions). The
# operator used to make a role of its own: no IAM condition can limit a trust policy, so CreateRole and
# UpdateAssumeRolePolicy on *-snapshots let it make a role trusting itself with DLM's account-wide
# snapshot rights (David Cisneros, @DavoCoder, terraform#609). Read by name, so the operator needs GetRole on this one
# role, not a list of every role in the account; a plan without it names the role it could not find.
data "aws_iam_role" "dlm" {
  count = var.request.backup_snapshot_days > 0 ? 1 : 0
  name  = "AWSDataLifecycleManagerDefaultRole"
}

resource "aws_dlm_lifecycle_policy" "snapshots" {
  count = var.request.backup_snapshot_days > 0 ? 1 : 0
  # DLM allows letters, digits, spaces, hyphens and underscores only.
  description        = "${var.request.name} LangSmith Lite data volume daily snapshots"
  execution_role_arn = data.aws_iam_role.dlm[0].arn
  state              = "ENABLED"

  policy_details {
    resource_types = ["VOLUME"]
    target_tags    = { "langsmith-lite/data" = var.request.name }

    schedule {
      name      = "daily"
      copy_tags = true
      create_rule {
        interval      = 24
        interval_unit = "HOURS"
        times         = ["03:00"]
      }
      retain_rule {
        count = var.request.backup_snapshot_days
      }
    }
  }
}

#------------------------------------------------------------------------------
# An experiment's sender: a machine beside the box that sends the load and reads the box over ssh, as a
# laptop would, with no laptop's upload in the way. Only while an experiment's install asks for it
# (sender_instance_type); it reaches the box on its private address, and only on ssh.
#------------------------------------------------------------------------------

resource "aws_security_group" "sender" {
  count       = var.request.sender_instance_type != "" ? 1 : 0
  name        = "${var.request.name}-sender"
  description = "LangSmith Lite sender: ssh from the operator; everything out"
  vpc_id      = local.subnet.vpc_id
  tags        = { Name = "${var.request.name}-sender" }
}

resource "aws_vpc_security_group_ingress_rule" "sender_ssh" {
  for_each          = var.request.sender_instance_type != "" ? toset(var.request.admin_cidrs) : toset([])
  security_group_id = aws_security_group.sender[0].id
  description       = "ssh"
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
}

resource "aws_vpc_security_group_egress_rule" "sender_all" {
  count             = var.request.sender_instance_type != "" ? 1 : 0
  security_group_id = aws_security_group.sender[0].id
  description       = "everything out"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

# The box admits the sender's ssh, which carries the load test's tunnels, and nothing else of it.
resource "aws_vpc_security_group_ingress_rule" "box_from_sender" {
  count                        = var.request.sender_instance_type != "" ? 1 : 0
  security_group_id            = aws_security_group.this.id
  description                  = "ssh from the experiment's sender"
  referenced_security_group_id = aws_security_group.sender[0].id
  ip_protocol                  = "tcp"
  from_port                    = 22
  to_port                      = 22
}

resource "aws_network_interface" "sender" {
  count           = var.request.sender_instance_type != "" ? 1 : 0
  subnet_id       = local.subnet.id
  security_groups = [aws_security_group.sender[0].id]
  tags            = { Name = "${var.request.name}-sender" }
}

resource "aws_instance" "sender" {
  count         = var.request.sender_instance_type != "" ? 1 : 0
  ami           = data.aws_ami.ubuntu.id
  instance_type = var.request.sender_instance_type
  key_name      = aws_key_pair.this.key_name

  primary_network_interface {
    network_interface_id = aws_network_interface.sender[0].id
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = 20
    encrypted             = true
    delete_on_termination = true
    tags                  = { Name = "${var.request.name}-sender" }
  }

  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  tags = { Name = "${var.request.name}-sender" }

  lifecycle {
    ignore_changes = [ami, user_data]
  }
}

# An interface made before the launch takes no public address at it, and the sender needs one, for ssh from
# the laptop and to fetch its tools: an Elastic IP for the life of the sender, released with it.
resource "aws_eip" "sender" {
  count      = var.request.sender_instance_type != "" ? 1 : 0
  instance   = aws_instance.sender[0].id
  domain     = "vpc"
  tags       = { Name = "${var.request.name}-sender" }
  depends_on = [aws_internet_gateway.this, aws_route_table_association.this]
}

# The domain's A record at the box's address, made with the box and moved with a rebuilt one, so a rebuild never
# leaves the domain on an address the box no longer holds (dns_zone; 2026-12-03, a record that still named the
# released address sent Let's Encrypt's challenge there). allow_overwrite: a record made by hand before is taken
# over, not refused.
resource "aws_route53_record" "domain" {
  count           = var.request.dns == null ? 0 : 1
  zone_id         = var.request.dns.zone
  name            = var.request.dns.name
  type            = "A"
  ttl             = 60
  records         = [aws_eip.this.public_ip]
  allow_overwrite = true
}
