#------------------------------------------------------------------------------
# A box: one Lite on one machine. Where the machine comes from and how it is reached; the Lite itself is
# lite = { ... }, whose every field install/variables.tf types, defaults and documents.
#------------------------------------------------------------------------------

variable "lite" {
  type        = any
  default     = {}
  description = "The Lite on this box: size, retention, access and the rest, as install/variables.tf's settings describe them. Typed and checked there, once for a box and a cluster's tenants alike."
}

#--- The machine --------------------------------------------------------------

variable "cloud" {
  type        = string
  default     = "baremetal"
  description = "Where the box comes from. baremetal: a machine you have, reached over ssh. aws: an EC2 instance, azure: a VM, gcp: a Compute Engine instance, each made by its own Terraform in box/<cloud>, which make up applies first. Everything after the machine is the same on all four. Many Lites on one Kubernetes cluster are cluster/'s."

  validation {
    condition     = contains(["baremetal", "aws", "azure", "gcp"], var.cloud)
    error_message = "cloud must be baremetal, aws, azure or gcp."
  }
}

variable "machine" {
  type = object({
    cpu          = number
    memory_gi    = number
    disk_gi      = number
    data_disk_gi = optional(number)
  })
  default     = null
  description = "The machine as it is, when it differs from the size's (a bare-metal box or a VM): vCPUs, GiB of memory, GiB of disk, and with data_path the GiB of that disk. make preflight and the install refuse a machine smaller than this."
}

variable "emulate_machine" {
  type        = bool
  default     = false
  description = "cloud = baremetal: cap every pod together at the size's machine, less what the size reserves for the system, so a smaller size is measured faithfully on a larger box (make experiment sets it). CPU and memory are capped; the disk's size and speed are not."

  validation {
    condition     = !var.emulate_machine || var.cloud == "baremetal"
    error_message = "emulate_machine is for cloud = baremetal: a provider's machine is already the size's."
  }
}

#--- A machine you ssh to ----------------------------------------------------

variable "ssh_host" {
  type        = string
  default     = ""
  description = "cloud = baremetal: the box's address or ssh alias. Ignored for aws, azure and gcp, which use the address their machine was given."
}

variable "ssh_user" {
  type        = string
  default     = ""
  description = "The ssh user. Empty: ~/.ssh/config's User for ssh_host on bare metal, the machine's own user on AWS, Azure and Google Cloud. It needs sudo to install and remove k3s (make up, make down), asked once per command; make status and make access run without it."
}

variable "ssh_port" {
  type        = number
  default     = null
  description = "The ssh port. Empty: ~/.ssh/config's Port for ssh_host, else 22."
}

variable "ssh_host_key" {
  type        = string
  default     = ""
  description = "cloud = baremetal: the machine's ssh host public key (ssh-ed25519 AAAA..., from ssh-keyscan on a network you trust, or /etc/ssh/ssh_host_ed25519_key.pub on the machine). Set, every ssh checks it strictly, the first included; empty, the first ssh trusts the key it is shown and refuses any change after."

  # The first ssh carries the license key and every generated password, so a machine's key can be named
  # before it is ever reached.
  validation {
    condition     = var.ssh_host_key == "" || can(regex("^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp[0-9]+) [A-Za-z0-9+/=]+$", trimspace(var.ssh_host_key)))
    error_message = "ssh_host_key must be one OpenSSH public key, type and key only (ssh-ed25519 AAAA...)."
  }
}

variable "data_path" {
  type        = string
  default     = ""
  description = "cloud = baremetal: a mounted filesystem for every store's volume (a second disk, a RAID, a SAN volume), kept apart from the system. The volumes go in its langsmith-lite folder, which make down removes; nothing else on it is touched. Set machine.data_disk_gi to its size. Empty: the volumes go on the root filesystem."

  validation {
    # Letters, digits and . _ - / only: make down passes it to a root shell on the box, where a quote or a
    # metacharacter would run as a command.
    condition     = var.data_path == "" || can(regex("^/[A-Za-z0-9._/-]+$", var.data_path))
    error_message = "data_path must be an absolute path of letters, digits and . _ - / only."
  }
}

#--- AWS, Azure and Google Cloud -----------------------------------------------

variable "region" {
  type        = string
  default     = null
  description = "cloud = aws, azure or gcp: the region. Unset: us-east-1 on AWS, eastus on Azure, us-central1 on Google Cloud, whose list prices the plan's cost uses; elsewhere set hourly_usd."
}

variable "subnet_id" {
  type        = string
  default     = ""
  description = "cloud = aws, azure or gcp: a subnet with a route to the internet for the machine (on Google Cloud a subnetwork's id, projects/<project>/regions/<region>/subnetworks/<name>, in the box's region). Empty: a network of the install's own on each (on AWS a VPC, a public subnet in a zone offering the instance type, an internet gateway), made and removed with the box."
}

variable "instance_type" {
  type        = string
  default     = ""
  description = "cloud = aws, azure or gcp: the EC2 instance type, Azure VM size or Compute Engine machine type. Empty: the box preset's (sizes.yaml). One with the preset's vCPUs and memory or more."
}

variable "data_disk_gi" {
  type        = number
  default     = null
  description = "cloud = aws, azure or gcp: GiB of the data disk, which holds every store's volume apart from the system disk and outlives the machine. Unset: the plan's volumes plus a fifth."
}

variable "backup_snapshot_days" {
  type        = number
  default     = 7
  description = "cloud = aws, azure or gcp: days of daily snapshots of the data disk kept (AWS Data Lifecycle Manager; Azure Backup's disk backup; a Compute Engine snapshot schedule). 0 turns them off."

  validation {
    condition     = var.backup_snapshot_days >= 0 && floor(var.backup_snapshot_days) == var.backup_snapshot_days
    error_message = "backup_snapshot_days must be a whole number of days, 0 or more."
  }
}

variable "azure_zone" {
  type        = string
  default     = "1"
  nullable    = false
  description = "cloud = azure: the availability zone of the VM and its data disk. Premium SSD v2 attaches only to a VM in a zone; pick one that offers the size's VM in your region."

  validation {
    condition     = contains(["1", "2", "3"], var.azure_zone)
    error_message = "azure_zone must be 1, 2 or 3."
  }
}

variable "azure_backup_soft_delete" {
  type        = string
  default     = "Off"
  nullable    = false
  description = "cloud = azure: backup vault soft delete. Set to On or AlwaysOn if your subscription requires it. Soft-deleted backups can block vault deletion; AlwaysOn cannot be turned off."

  validation {
    condition     = contains(["Off", "On", "AlwaysOn"], var.azure_backup_soft_delete)
    error_message = "azure_backup_soft_delete must be Off, On, or AlwaysOn."
  }
}

variable "project" {
  type        = string
  default     = null
  description = "cloud = gcp: the Google Cloud project the box is made in. Required there: the google provider reads no gcloud configuration, so it is never guessed."
}

variable "gcp_zone" {
  type        = string
  default     = null
  description = "cloud = gcp: the zone of the instance and its data disk, which attaches only in its own zone. Unset: the region's first zone; set one that offers the machine type if that one does not."

  validation {
    condition     = var.gcp_zone == null || can(regex("^[a-z]+-[a-z]+[0-9]+-[a-z]$", var.gcp_zone))
    error_message = "gcp_zone must be a zone, such as us-central1-a."
  }
}

variable "hourly_usd" {
  type        = number
  default     = null
  description = "cloud = aws, azure or gcp: the machine's price an hour, for the plan's cost estimate, when it is not the list price sizes.yaml holds (another region, a reservation, a discount)."
}

variable "admin_cidrs" {
  type        = list(string)
  default     = []
  description = "cloud = aws, azure or gcp: who may reach ssh (port 22). Your address, as a /32."

  validation {
    condition     = alltrue([for c in var.admin_cidrs : can(cidrhost(c, 0)) && try(tonumber(split("/", c)[1]) >= 8, false)])
    error_message = "admin_cidrs must be CIDR blocks, such as 203.0.113.7/32, none wider than /8: ssh to the box is root through sudo."
  }
}

variable "host" {
  type = object({
    address      = string
    user         = string
    host_key     = string
    id           = optional(string)
    data_devices = list(string)
    data_disk_gi = optional(number)
  })
  default     = null
  description = "cloud = aws, azure or gcp: the machine box/<cloud> made, which make up writes to host.auto.tfvars.json from that Terraform's outputs. Never set by hand: its address, ssh user and host key, the device paths its data disk may appear at, and that disk's size."

  # The device paths reach a shell on the box (make preflight, the install's lite.env), so only a path
  # under /dev of plain characters and the glob AWS's needs is accepted: a tampered host.auto.tfvars.json
  # could otherwise run a command there.
  validation {
    condition     = var.host == null || alltrue([for d in try(var.host.data_devices, []) : can(regex("^/dev/[A-Za-z0-9._/*-]+$", d))])
    error_message = "host.data_devices must be paths under /dev of letters, digits and . _ - / * only. host.auto.tfvars.json is written by make up from box/<cloud>'s outputs: make up again rewrites it."
  }
}

#--- Reaching it --------------------------------------------------------------

variable "access_cidrs" {
  type        = list(string)
  default     = []
  description = "Who may reach HTTPS on an aws, azure or gcp box with access = ip or dns. Empty: nobody but through make access. Let's Encrypt's HTTP challenge needs port 80 open to 0.0.0.0/0."

  validation {
    condition     = alltrue([for c in var.access_cidrs : can(cidrhost(c, 0))])
    error_message = "access_cidrs must be CIDR blocks, such as 203.0.113.0/24."
  }
}

variable "sender" {
  type        = bool
  default     = false
  description = "cloud = aws, azure or gcp: a throwaway machine beside the box, in its network, that make soak and the experiments send their load from (install/sizes.yaml, sender). sender = false, or make down, removes it."
}

variable "tags" {
  type        = map(string)
  default     = {}
  description = "cloud = aws, azure or gcp: tags on everything the machine's Terraform makes, beside langsmith-lite, which Lite's permissions key on and these cannot replace (on Google Cloud labels: lowercase keys and values). Use this for any tags required by your cloud account."

  validation {
    condition     = !contains(keys(var.tags), "langsmith-lite")
    error_message = "tags may not set langsmith-lite: Lite sets it to the install's name, and its permissions key on it."
  }
}

variable "acme_email" {
  type        = string
  default     = ""
  description = "The email Let's Encrypt registers the certificate to, for lite.access = dns."
}

#--- Versions -----------------------------------------------------------------

variable "resolved" {
  type = object({
    charts        = map(string)
    app_versions  = map(string)
    scrape_values = optional(string, "")
  })
  default     = null
  description = "Written to box/resolved.auto.tfvars.json by make plan (lib/versions.sh): the exact versions pins.yaml's lines resolve to, their appVersions, and the chart's own Prometheus scrape values at that release. null in the offline tests, where each chart keeps its line."
}

#--- Secrets: from box/installs/<name>/.secrets.env as TF_VAR_ variables, never in a tfvars ---

variable "langsmith_license_key" {
  type        = string
  default     = ""
  sensitive   = true
  description = "The LangSmith license key. make up asks for it once and keeps it in box/installs/<name>/.secrets.env (make secrets changes it); bin/lite passes it to Terraform as TF_VAR_langsmith_license_key."
}

variable "tunnel_token" {
  type        = string
  default     = ""
  sensitive   = true
  description = "access = tunnel: the Cloudflare Tunnel's token. make secrets saves it."
}

variable "store_credentials" {
  type = object({
    postgres_password       = optional(string, "")
    redis_password          = optional(string, "")
    object_store_access_key = optional(string, "")
    object_store_secret_key = optional(string, "")
  })
  default     = {}
  sensitive   = true
  description = "lite.stores: the credentials of the stores of your own (install/variables.tf, store_credentials), from box/installs/<name>/.secrets.env's STORE_CREDENTIALS line as TF_VAR_store_credentials."
}

variable "azure_resource_group" {
  type        = string
  default     = ""
  description = "cloud = azure: a resource group an administrator made, to make the box in, with the operator's roles assigned on it alone (OPERATE.md, Permissions). Empty: the box makes a group of its own, which needs the roles on the subscription."
}

variable "dns_zone" {
  type        = string
  default     = ""
  description = "cloud = aws, azure or gcp with access = dns: the zone that holds lite.domain, in the box's own account, so make up writes the domain's A record at the box's address and moves it with a rebuilt box. aws: the Route 53 hosted zone's id; azure: <resource group>/<zone>; gcp: the Cloud DNS managed zone's name, in project. Empty: the record is yours, and make up waits for it before installing (OPERATE.md, Reaching it)."

  validation {
    condition = var.dns_zone == "" || (
      var.cloud == "aws" ? can(regex("^Z[A-Z0-9]{1,31}$", var.dns_zone)) :
      var.cloud == "azure" ? can(regex("^[A-Za-z0-9._()-]{1,90}/[a-z0-9.-]{1,253}$", var.dns_zone)) :
      var.cloud == "gcp" ? can(regex("^[a-z][a-z0-9-]{0,62}$", var.dns_zone)) : false
    )
    error_message = "dns_zone is a Route 53 hosted zone id on aws (Z...), <resource group>/<zone> on azure, or a Cloud DNS managed zone's name on gcp; a box on bare metal has none."
  }
  validation {
    condition     = var.dns_zone == "" || try(var.lite.access, "") == "dns"
    error_message = "dns_zone writes the domain's record for access = dns: set lite.access = \"dns\" and lite.domain, or leave dns_zone empty."
  }
}
