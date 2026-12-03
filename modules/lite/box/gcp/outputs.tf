# What make up writes into the install's var.host (../variables.tf).
output "host" {
  value = {
    address = google_compute_address.this.address
    user    = local.user
    # The instance whose serial console holds its host key: make up reads the key once a new instance is made.
    id = google_compute_instance.this.id
    # The guest's udev rules link a disk by the name it was attached under, on SCSI and NVMe machines.
    data_devices = ["/dev/disk/by-id/google-${google_compute_attached_disk.data.device_name}"]
    # The disk as it is: the next plan never asks for less (../disks.tf).
    data_disk_gi = google_compute_disk.data.size
  }
  description = "The instance as the install reaches it: its fixed address, ssh user and id, where its data disk appears, and its size."
}

output "login_key" {
  value       = tls_private_key.login.private_key_openssh
  sensitive   = true
  description = "The ssh user's private key: make up writes it to the install's folder, mode 600."
}

output "instance" {
  value       = { name = google_compute_instance.this.name, zone = google_compute_instance.this.zone }
  description = "The instance, for the console and gcloud compute."
}

output "machine_type" {
  value       = google_compute_instance.this.machine_type
  description = "The machine type, for the plan tests."
}

output "ssh_rules" {
  value       = sort(google_compute_firewall.ssh.source_ranges)
  description = "The CIDRs ssh is open to."
}

output "web_rules" {
  value       = sort(flatten([for port, rule in google_compute_firewall.web : [for cidr in rule.source_ranges : "${port}-${cidr}"]]))
  description = "Each <port>-<cidr> LangSmith is open on."
}

output "data_disk" {
  value       = google_compute_disk.data.name
  description = "The data disk: make down names its snapshots by it."
}
