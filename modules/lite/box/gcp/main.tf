#------------------------------------------------------------------------------
# One Compute Engine instance for Lite: Ubuntu 24.04 LTS, a Hyperdisk Balanced disk of its own for the stores,
# a fixed public address, and firewall rules that admit ssh from the operator and HTTPS only when LangSmith
# is served on the address. k3s and everything on it are installed over ssh, so this root makes a machine
# and nothing more. Its own Terraform, applied by make up before the install's (../hosts.tf says why), from
# the install's host_request.
#------------------------------------------------------------------------------

locals {
  r = var.request
  # The firewall rules reach the instance by this network tag, so they admit nothing else on a network
  # that subnet_id names.
  tag  = "langsmith-lite-${local.r.name}"
  user = "ubuntu"
  # The name the data disk is attached under: the guest's udev rules link it as
  # /dev/disk/by-id/google-<name>, on SCSI and NVMe machines alike (outputs.tf).
  data_device_name = "lite-data"
  # The region's first zone, by name, that offers the machine type, unless one is asked for (gcp_zone), as
  # box/aws picks its subnet's zone: N4 is not in every zone. The instance and its data disk are zonal, and
  # the disk attaches only in its own zone; both keep the zone they were made in (ignore_changes below).
  offering = sort([for zone, types in data.google_compute_machine_types.offered : zone if length(types.machine_types) > 0])
  zone     = local.r.zone != null ? local.r.zone : try(local.offering[0], null)
}

# Every zone of the region, whatever its status: a zone reported down on one plan and up on the next moved
# the choice, and the instance and its disk with it (Robin, @robin-agent, terraform#615).
data "google_compute_zones" "region" {
  region = local.r.region
}

data "google_compute_machine_types" "offered" {
  for_each = local.r.zone == null ? toset(data.google_compute_zones.region.names) : toset([])
  zone     = each.key
  filter   = "name = \"${local.r.instance_type}\""
}

# Canonical's Ubuntu 24.04 LTS, the newest image of its family at the first apply. ignore_changes below
# keeps a newer image from replacing the instance, and its data, on a later apply.
data "google_compute_image" "ubuntu" {
  project = "ubuntu-os-cloud"
  family  = "ubuntu-2404-lts-${local.r.arch}"
}

#--- The network: the install's own unless subnet_id names one ----------------------------------------------

# One instance needs a handful of addresses, outside k3s's pod and service ranges (10.42.0.0/16,
# 10.43.0.0/16), which the node routes itself. The instance has a public address, so no NAT.
resource "google_compute_network" "this" {
  count                   = local.r.subnet_id == "" ? 1 : 0
  name                    = local.r.name
  auto_create_subnetworks = false
}

# Flow logs and Private Google Access as cluster/gcp's subnetwork has them.
resource "google_compute_subnetwork" "this" {
  count                    = local.r.subnet_id == "" ? 1 : 0
  name                     = local.r.name
  network                  = google_compute_network.this[0].id
  region                   = local.r.region
  ip_cidr_range            = "10.200.0.0/24"
  private_ip_google_access = true

  log_config {
    aggregation_interval = "INTERVAL_10_MIN"
    flow_sampling        = 0.5
    metadata             = "INCLUDE_ALL_METADATA"
  }
}

data "google_compute_subnetwork" "given" {
  count     = local.r.subnet_id != "" ? 1 : 0
  self_link = local.r.subnet_id
}

locals {
  subnet = local.r.subnet_id != "" ? {
    id = data.google_compute_subnetwork.given[0].id, network = data.google_compute_subnetwork.given[0].network
    } : {
    id = google_compute_subnetwork.this[0].id, network = google_compute_network.this[0].id
  }
}

# A VPC denies every ingress it is not told to allow and allows every egress: k3s's installer, the charts
# and the images come from the internet.
resource "google_compute_firewall" "ssh" {
  name          = "${local.r.name}-ssh"
  network       = local.subnet.network
  description   = "LangSmith Lite: ssh from the operator"
  direction     = "INGRESS"
  source_ranges = local.r.admin_cidrs
  target_tags   = [local.tag]

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

# 443 from access_cidrs for ip and dns; 80 from anywhere for dns, for Let's Encrypt's HTTP challenge and
# the redirect. A rule with no source is refused, so 443 with no access_cidrs makes none: nobody but make
# access, as on AWS and Azure.
resource "google_compute_firewall" "web" {
  for_each = merge(
    contains(local.r.web_ports, 443) && length(local.r.access_cidrs) > 0 ? { "443" = local.r.access_cidrs } : {},
    contains(local.r.web_ports, 80) ? { "80" = ["0.0.0.0/0"] } : {},
  )
  name          = "${local.r.name}-web-${each.key}"
  network       = local.subnet.network
  description   = "LangSmith Lite over ${each.key == "443" ? "HTTPS" : "HTTP (redirected to HTTPS, and the ACME HTTP challenge)"}"
  direction     = "INGRESS"
  source_ranges = each.value
  target_tags   = [local.tag]

  allow {
    protocol = "tcp"
    ports    = [each.key]
  }
}

# A fixed address: a DNS record and the operator's ssh config outlive a stop and start.
resource "google_compute_address" "this" {
  name   = local.r.name
  region = local.r.region
}

#--- The instance --------------------------------------------------------------------------------------------

# The login key for the ssh user, made here (../aws/main.tf says why). No host key is made here: the instance
# makes its own at first boot and cloud-init prints the public half on its serial console, where make up reads
# it (lib/deploy.sh, console_host_key), as on AWS and Azure. Ubuntu's image already tells Google's guest agent
# to leave the host keys to cloud-init (set_host_keys = false).
resource "tls_private_key" "login" {
  algorithm = "ED25519"
}

locals {
  key_to_console = "printf '%s\\n%s\\n%s\\n' '-----BEGIN SSH HOST KEY KEYS-----' \"$(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)\" '-----END SSH HOST KEY KEYS-----' >/dev/ttyS0"

  # The pods (k3s's 10.42.0.0/16) are kept from the metadata server's API: dropped in the raw table, before
  # k3s's or kube-router's own rules, on every boot. Its DNS (53) stays open: the same address is the VM's
  # resolver, and CoreDNS forwards to it. Dropping everything left the cluster resolving nothing, and the first
  # install failed pulling its charts.
  cloud_config = "#cloud-config\n${yamlencode({
    write_files = [
      {
        path        = "/etc/systemd/system/langsmith-lite-metadata.service"
        permissions = "0644"
        content     = <<-UNIT
          [Unit]
          Description=LangSmith Lite: the pods never reach the metadata server's API
          Before=k3s.service
          After=network-pre.target

          [Service]
          Type=oneshot
          RemainAfterExit=yes
          ExecStart=/bin/sh -c 'iptables -t raw -C PREROUTING -s 10.42.0.0/16 -d 169.254.169.254/32 -p tcp ! --dport 53 -j DROP 2>/dev/null || iptables -t raw -I PREROUTING -s 10.42.0.0/16 -d 169.254.169.254/32 -p tcp ! --dport 53 -j DROP'

          [Install]
          WantedBy=multi-user.target
        UNIT
      },
    ]
    runcmd = [
      ["systemctl", "enable", "--now", "langsmith-lite-metadata.service"],
      # The public host key on the serial port, where make up reads it, in cloud-init's own block. cloud-init
      # prints it as the boot ends, when the login prompt takes the serial port: the block was cut off mid-line
      # on a new instance and make up waited for it 10 minutes. Written in one write, and again 30 s later.
      ["sh", "-c", local.key_to_console],
      ["sh", "-c", "(sleep 30; ${local.key_to_console}) >/dev/null 2>&1 &"],
    ]
  })}"
}

resource "google_compute_instance" "this" {
  name         = local.r.name
  machine_type = local.r.instance_type
  zone         = local.zone
  tags         = [local.tag]
  # A larger machine type is a stop and start, not a new instance.
  allow_stopping_for_update = true

  # N4 takes Hyperdisk only, so the system disk is Hyperdisk Balanced too, at the IOPS and MiB/s it gives free.
  boot_disk {
    auto_delete = true
    initialize_params {
      image                  = data.google_compute_image.ubuntu.self_link
      size                   = local.r.system_disk_gi
      type                   = "hyperdisk-balanced"
      provisioned_iops       = 3000
      provisioned_throughput = 140
    }
  }

  network_interface {
    subnetwork = local.subnet.id
    access_config {
      nat_ip = google_compute_address.this.address
    }
  }

  # No service account: nothing on the box calls a Google API, so a pod that reached the metadata server
  # would find no token there. Nothing secret is in the metadata: the boot script and a public login key.
  metadata = {
    user-data = local.cloud_config
    # The login key is the instance's alone: the project's keys and OS Login, which would replace them,
    # are off for it. An organization policy that requires OS Login refuses this instance.
    ssh-keys               = "${local.user}:${trimspace(tls_private_key.login.public_key_openssh)}"
    block-project-ssh-keys = "TRUE"
    enable-oslogin         = "FALSE"
  }

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  # A newer image or a changed boot script would replace the instance; the data disk is attached apart. An
  # instance made with a host key in its boot script keeps the key it booted with.
  lifecycle {
    ignore_changes = [zone, boot_disk[0].initialize_params[0].image, metadata["user-data"], attached_disk]

    precondition {
      condition     = local.zone != null
      error_message = "No zone of ${local.r.region} offers ${local.r.instance_type}: set gcp_zone to one that does, or region to another."
    }
  }
}

#--- The data disk -------------------------------------------------------------------------------------------

# The stores use a disk of their own, Hyperdisk Balanced, its IOPS and MiB/s provisioned from the size's rating
# (sizes.yaml, data_disk), as io2 on AWS and Premium SSD v2 on Azure: on pd-ssd, whose IOPS follow its size,
# box s fell behind at its rating, each object write 33 ms with the disk 6% busy (David Cisneros, @DavoCoder,
# terraform#615). Replacing the instance is not a data recovery procedure; replacing the disk or running make
# down deletes it.
resource "google_compute_disk" "data" {
  name                   = "${local.r.name}-data"
  type                   = "hyperdisk-balanced"
  zone                   = local.zone
  size                   = local.r.data_disk_gi
  provisioned_iops       = local.r.data_disk_iops
  provisioned_throughput = local.r.data_disk_mbps
  labels                 = { "langsmith-lite-data" = local.r.name }

  lifecycle {
    ignore_changes = [zone]
  }
}

resource "google_compute_attached_disk" "data" {
  disk        = google_compute_disk.data.id
  instance    = google_compute_instance.this.id
  device_name = local.data_device_name
  mode        = "READ_WRITE"
}

# Daily snapshots of the data disk: crash-consistent copies Postgres and RustFS recover from, kept
# backup_snapshot_days in the disk's region. They outlive the disk (KEEP_AUTO_SNAPSHOTS), as on AWS: the
# last copy of the data after make down, which says how to delete them.
resource "google_compute_resource_policy" "snapshots" {
  count  = local.r.backup_snapshot_days > 0 ? 1 : 0
  name   = "${local.r.name}-snapshots"
  region = local.r.region

  snapshot_schedule_policy {
    schedule {
      daily_schedule {
        days_in_cycle = 1
        start_time    = "03:00"
      }
    }
    retention_policy {
      max_retention_days    = local.r.backup_snapshot_days
      on_source_disk_delete = "KEEP_AUTO_SNAPSHOTS"
    }
    snapshot_properties {
      labels            = { "langsmith-lite-data" = local.r.name }
      storage_locations = [local.r.region]
    }
  }
}

resource "google_compute_disk_resource_policy_attachment" "snapshots" {
  count = local.r.backup_snapshot_days > 0 ? 1 : 0
  name  = google_compute_resource_policy.snapshots[0].name
  disk  = google_compute_disk.data.name
  zone  = google_compute_disk.data.zone
}

#------------------------------------------------------------------------------
# The sender (sender = true): a throwaway instance in the box's network that make soak and the experiments send
# their load from, so a laptop's upload never caps a run. It reaches the box on its private address, over ssh,
# as the laptop would, and nothing else of the box; only ssh from the operator reaches it. No service account,
# the same login key, and its host key written to its serial port as the box's is, where make up reads it.
#------------------------------------------------------------------------------

locals {
  sender     = local.r.sender_instance_type != ""
  sender_tag = "${local.tag}-sender"
}

resource "google_compute_firewall" "sender_ssh" {
  count         = local.sender ? 1 : 0
  name          = "${local.r.name}-sender-ssh"
  network       = local.subnet.network
  description   = "LangSmith Lite sender: ssh from the operator"
  direction     = "INGRESS"
  source_ranges = local.r.admin_cidrs
  target_tags   = [local.sender_tag]

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

resource "google_compute_firewall" "box_from_sender" {
  count       = local.sender ? 1 : 0
  name        = "${local.r.name}-from-sender"
  network     = local.subnet.network
  description = "LangSmith Lite: ssh from the sender, which carries the load test's tunnels"
  direction   = "INGRESS"
  source_tags = [local.sender_tag]
  target_tags = [local.tag]

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

resource "google_compute_instance" "sender" {
  count        = local.sender ? 1 : 0
  name         = "${local.r.name}-sender"
  machine_type = local.r.sender_instance_type
  zone         = google_compute_instance.this.zone
  tags         = [local.sender_tag]

  boot_disk {
    auto_delete = true
    initialize_params {
      image                  = data.google_compute_image.ubuntu.self_link
      size                   = 20
      type                   = "hyperdisk-balanced"
      provisioned_iops       = 3000
      provisioned_throughput = 140
    }
  }

  network_interface {
    subnetwork = local.subnet.id
    access_config {}
  }

  metadata = {
    user-data              = "#cloud-config\n${yamlencode({ runcmd = [["sh", "-c", local.key_to_console], ["sh", "-c", "(sleep 30; ${local.key_to_console}) >/dev/null 2>&1 &"]] })}"
    ssh-keys               = "${local.user}:${trimspace(tls_private_key.login.public_key_openssh)}"
    block-project-ssh-keys = "TRUE"
    enable-oslogin         = "FALSE"
  }

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  lifecycle {
    ignore_changes = [boot_disk[0].initialize_params[0].image, metadata["user-data"]]
  }
}

# The domain's A record at the box's address, made with the box and moved with a rebuilt one (dns_zone, as box/aws
# makes its), in the project's Cloud DNS managed zone.
resource "google_dns_record_set" "domain" {
  count        = local.r.dns == null ? 0 : 1
  managed_zone = local.r.dns.zone
  name         = "${local.r.dns.name}."
  type         = "A"
  ttl          = 60
  rrdatas      = [google_compute_address.this.address]
}
