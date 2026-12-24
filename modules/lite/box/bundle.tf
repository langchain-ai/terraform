#------------------------------------------------------------------------------
# How the releases reach a box: every file k3s needs, as one sensitive output that make up streams over
# ssh and box/install.sh installs through k3s's own controllers (k3s applies its manifests folder,
# helm-controller installs each HelmChart there). Nothing on the laptop talks to the box's API.
#
#   lite.env                    what box/install.sh checks and uses
#   k3s-config.yaml             /etc/rancher/k3s/config.yaml
#   secrets.yaml                applied, then deleted from the box
#   lite-00-base.yaml           namespaces, the priority class, the storage class, Traefik's settings
#   lite-NN-<release>.yaml      one HelmChart a release, in install order (releases.tf)
#   lite-90-tunnel.yaml         cloudflared, with access = tunnel
#------------------------------------------------------------------------------

locals {
  helm_charts = {
    for name, r in module.lite.releases.each : name => join("", concat(
      ["---\n${yamlencode({
        apiVersion = "helm.cattle.io/v1"
        kind       = "HelmChart"
        metadata   = { name = name, namespace = "kube-system", labels = local.label }
        spec = merge(r.chart, {
          targetNamespace = r.namespace
          valuesContent   = yamlencode(r.values)
          # A first install pulls every image, and LangSmith's migrations run inside it.
          timeout = "20m0s"
          # abort, not reinstall: on a failed upgrade helm-controller would otherwise uninstall the
          # release, and with it the stores' StatefulSets.
          failurePolicy = "abort"
        })
      })}"],
      # A HelmChartConfig of the same name is helm-controller's second -f values layer.
      r.layer == "" ? [] : ["---\n${yamlencode({
        apiVersion = "helm.cattle.io/v1"
        kind       = "HelmChartConfig"
        metadata   = { name = name, namespace = "kube-system" }
        spec       = { valuesContent = r.layer }
      })}"],
    ))
  }

  box_objects = concat(module.lite.objects, [
    # k3s's local-path class deletes a volume with its claim; the stores' volumes must outlive it.
    {
      apiVersion        = "storage.k8s.io/v1"
      kind              = "StorageClass"
      metadata          = { name = "local-path-retain" }
      provisioner       = "rancher.io/local-path"
      reclaimPolicy     = "Retain"
      volumeBindingMode = "WaitForFirstConsumer"
    },
    {
      apiVersion = "helm.cattle.io/v1"
      kind       = "HelmChartConfig"
      metadata   = { name = "traefik", namespace = "kube-system" }
      spec       = { valuesContent = yamlencode(local.traefik_values) }
    },
  ], local.operator)

  # The ssh user's access: a ServiceAccount allowed what make status, access, verify and soak use. It was
  # k3s's admin kubeconfig, which made the ssh user cluster-admin without sudo (a way around a sudo that
  # needs a security key's touch) and which make verify copied to the laptop.
  # nodes/proxy is left out: its GET opens a kubelet exec. The load test reads each pod's CPU as unread;
  # Prometheus has it.
  operator_name = "langsmith-lite-operator"
  # A sender's run holds a token of this account, which expires: the operator's rights without the right to
  # mint a token. Minted for the operator's own account, the token could mint itself another, and its expiry
  # bounded nothing (Robin, @robin-agent, terraform#591).
  sender_name = "langsmith-lite-sender"
  operator_subjects = [
    { kind = "ServiceAccount", name = local.operator_name, namespace = "kube-system" },
    { kind = "ServiceAccount", name = local.sender_name, namespace = "kube-system" },
  ]
  operator = concat(
    [
      { apiVersion = "v1", kind = "ServiceAccount", metadata = { name = local.operator_name, namespace = "kube-system", labels = local.label } },
      { apiVersion = "v1", kind = "ServiceAccount", metadata = { name = local.sender_name, namespace = "kube-system", labels = local.label } },
      {
        apiVersion = "v1", kind = "Secret", type = "kubernetes.io/service-account-token"
        metadata   = { name = local.operator_name, namespace = "kube-system", labels = local.label, annotations = { "kubernetes.io/service-account.name" = local.operator_name } }
      },
      {
        apiVersion = "rbac.authorization.k8s.io/v1", kind = "ClusterRole", metadata = { name = "${local.operator_name}-read", labels = local.label }
        rules = [
          { apiGroups = [""], resources = ["pods", "services", "persistentvolumeclaims", "persistentvolumes", "nodes", "namespaces", "events"], verbs = ["get", "list", "watch"] },
          { apiGroups = ["apps"], resources = ["deployments", "statefulsets", "daemonsets", "replicasets"], verbs = ["get", "list", "watch"] },
          { apiGroups = ["batch"], resources = ["jobs"], verbs = ["get", "list", "watch"] },
          { apiGroups = ["autoscaling"], resources = ["horizontalpodautoscalers"], verbs = ["get", "list", "watch"] },
          { apiGroups = ["helm.cattle.io"], resources = ["helmcharts", "helmchartconfigs"], verbs = ["get", "list", "watch"] },
          { apiGroups = ["metrics.k8s.io"], resources = ["pods", "nodes"], verbs = ["get", "list"] },
          { nonResourceURLs = ["/readyz", "/livez", "/healthz", "/version"], verbs = ["get"] },
        ]
      },
      {
        apiVersion = "rbac.authorization.k8s.io/v1", kind = "ClusterRoleBinding", metadata = { name = "${local.operator_name}-read", labels = local.label }
        roleRef    = { apiGroup = "rbac.authorization.k8s.io", kind = "ClusterRole", name = "${local.operator_name}-read" }
        subjects   = local.operator_subjects
      },
      # In the install's own namespaces: logs, tunnels, the services' proxy, and exec (the load test reads
      # Redis INFO and Postgres's connections in their pods).
      {
        apiVersion = "rbac.authorization.k8s.io/v1", kind = "ClusterRole", metadata = { name = "${local.operator_name}-operate", labels = local.label }
        rules = [
          { apiGroups = [""], resources = ["pods/log", "services/proxy", "pods/proxy"], verbs = ["get"] },
          { apiGroups = [""], resources = ["pods/portforward", "pods/exec"], verbs = ["create", "get"] },
        ]
      },
      # In kube-system: a tunnel to Traefik, nothing more.
      {
        apiVersion = "rbac.authorization.k8s.io/v1", kind = "Role", metadata = { name = "${local.operator_name}-forward", namespace = "kube-system", labels = local.label }
        rules      = [{ apiGroups = [""], resources = ["pods/portforward"], verbs = ["create", "get"] }]
      },
      {
        apiVersion = "rbac.authorization.k8s.io/v1", kind = "RoleBinding", metadata = { name = "${local.operator_name}-forward", namespace = "kube-system", labels = local.label }
        roleRef    = { apiGroup = "rbac.authorization.k8s.io", kind = "Role", name = "${local.operator_name}-forward" }
        subjects   = local.operator_subjects
      },
      # The operator mints a sender's token, which expires, for one run (lib/sender.sh): its own never does.
      {
        apiVersion = "rbac.authorization.k8s.io/v1", kind = "Role", metadata = { name = "${local.operator_name}-mint", namespace = "kube-system", labels = local.label }
        rules      = [{ apiGroups = [""], resources = ["serviceaccounts/token"], resourceNames = [local.sender_name], verbs = ["create"] }]
      },
      {
        apiVersion = "rbac.authorization.k8s.io/v1", kind = "RoleBinding", metadata = { name = "${local.operator_name}-mint", namespace = "kube-system", labels = local.label }
        roleRef    = { apiGroup = "rbac.authorization.k8s.io", kind = "Role", name = "${local.operator_name}-mint" }
        subjects   = [{ kind = "ServiceAccount", name = local.operator_name, namespace = "kube-system" }]
      },
      # In LangSmith's namespace: ingest-queue's replicas, nothing else, for the durability experiment's
      # stall and for starting it again (OPERATE.md). Without it the stall's scale to 0 was refused, unseen,
      # and the stall ran with ingest never stopped.
      {
        apiVersion = "rbac.authorization.k8s.io/v1", kind = "Role", metadata = { name = "${local.operator_name}-stall", namespace = local.ns.langsmith, labels = local.label }
        rules      = [{ apiGroups = ["apps"], resources = ["deployments/scale"], resourceNames = ["langsmith-ingest-queue"], verbs = ["get", "patch", "update"] }]
      },
      {
        apiVersion = "rbac.authorization.k8s.io/v1", kind = "RoleBinding", metadata = { name = "${local.operator_name}-stall", namespace = local.ns.langsmith, labels = local.label }
        roleRef    = { apiGroup = "rbac.authorization.k8s.io", kind = "Role", name = "${local.operator_name}-stall" }
        subjects   = local.operator_subjects
      },
    ],
    [for n in [for o in module.lite.objects : o.metadata if o.kind == "Namespace"] : {
      apiVersion = "rbac.authorization.k8s.io/v1", kind = "RoleBinding", metadata = { name = "${local.operator_name}-operate", namespace = n.name, labels = local.label }
      roleRef    = { apiGroup = "rbac.authorization.k8s.io", kind = "ClusterRole", name = "${local.operator_name}-operate" }
      subjects   = local.operator_subjects
    } if n.name != local.ns.tunnel],
  )

  # The public hostname and its service (http://traefik.kube-system.svc.cluster.local:80) are set on the
  # tunnel in Cloudflare.
  tunnel = {
    apiVersion = "apps/v1"
    kind       = "Deployment"
    metadata   = { name = "cloudflared", namespace = local.ns.tunnel, labels = local.label }
    spec = {
      replicas = 1
      selector = { matchLabels = { app = "cloudflared" } }
      template = {
        metadata = { labels = merge({ app = "cloudflared" }, local.label) }
        spec = {
          containers = [{
            name          = "cloudflared"
            image         = module.lite.pins.images.cloudflared
            args          = ["tunnel", "--no-autoupdate", "--metrics", "0.0.0.0:2000", "run"]
            env           = [{ name = "TUNNEL_TOKEN", valueFrom = { secretKeyRef = { name = "cloudflared", key = "token" } } }]
            resources     = try(module.lite.plan.k8s.cloudflared, {})
            livenessProbe = { httpGet = { path = "/ready", port = 2000 }, initialDelaySeconds = 10, periodSeconds = 10 }
            # The restricted Pod Security profile its namespace enforces also requires every capability
            # dropped and the runtime's seccomp profile: without them admission refused the pod and the
            # tunnel never came up (the render tests run no admission).
            securityContext = {
              allowPrivilegeEscalation = false, readOnlyRootFilesystem = true, runAsNonRoot = true, runAsUser = 65532
              capabilities             = { drop = ["ALL"] }, seccompProfile = { type = "RuntimeDefault" }
            }
          }]
        }
      }
    }
  }

  k3s_config = merge(
    {
      "write-kubeconfig-mode" = "0600"
      "node-name"             = local.name
      "node-label"            = ["langsmith-lite/instance=${local.name}"]
      "secrets-encryption"    = true
      "kubelet-arg" = [
        "system-reserved=cpu=${module.lite.plan.reserved.cpu_m}m,memory=${module.lite.plan.reserved.mem_mi}Mi",
        # Evict pods before a disk fills, rather than let a store fill the disk the system needs.
        "eviction-hard=memory.available<200Mi,nodefs.available<10%,imagefs.available<15%",
        "image-gc-high-threshold=80",
        "image-gc-low-threshold=70",
      ]
    },
    # A folder of Lite's own under data_path, never data_path itself: make down removes this folder whole, and
    # with the volumes at data_path's top it removed every pvc-* there, whoever made it (Robin, @robin-agent,
    # terraform#591).
    var.data_path != "" ? { "default-local-storage-path" = "${var.data_path}/langsmith-lite" } : {},
  )

  lite_env = {
    NAME           = local.name
    K3S_VERSION    = module.lite.pins.k3s
    MACHINE_CPU    = tostring(module.lite.plan.machine.cpu)
    MACHINE_MEM_GI = tostring(module.lite.plan.machine.memory_gi)
    # emulate_machine caps CPU and memory, not the disk: an experiment's box need only hold the plan's
    # volumes and the system, not the size's whole disk. l's 5,120 GiB refused the lab server's 3,725
    # (2026-12-01), which holds l's volumes at the default TTLs.
    MACHINE_DISK_GI = tostring(var.emulate_machine ? module.lite.plan.volumes_total_gi + local.sizes.system_disk_gi : local.system_disk_gi)
    # What a first install must find free there: the volumes when they share the disk, and the images. The
    # whole disk was asked free, which a provider's 40 GiB system disk, formatted to 37 with the OS on it,
    # could never be (EC2, 2026-12-02).
    DISK_FREE_GI = tostring((local.data_disk_separate ? 0 : module.lite.plan.volumes_total_gi) + local.sizes.images_gi)
    DATA_DISK_GI = tostring(local.data_disk_gi)
    DATA_MOUNT   = local.data_mount
    # Where a provider's data disk may appear, as the machine's own Terraform says: the install mounts the
    # first that exists at DATA_MOUNT.
    DATA_DEVICES = join(" ", try(var.host.data_devices, []))
    ACCESS       = local.settings.access
    NS           = local.ns.langsmith
    NS_DATA      = local.ns.data
    NS_OBSERVE   = local.ns.observe
    RELEASES     = join(" ", module.lite.releases.order)
    # The stores' StatefulSets the install waits for; none for a store of the operator's own.
    STORES         = join(" ", module.lite.plan.stores.in_cluster)
    DATASTORES_TGZ = module.lite.releases.datastores_tgz
    # The pods' share of the size's machine, the cap emulate_machine sets; 0 for no cap.
    POD_CPU_M  = tostring(var.emulate_machine ? module.lite.plan.machine.cpu * 1000 - module.lite.plan.reserved.cpu_m : 0)
    POD_MEM_MI = tostring(var.emulate_machine ? module.lite.plan.machine.memory_gi * 1024 - module.lite.plan.reserved.mem_mi : 0)
  }

  bundle = merge(
    {
      "lite.env"          = join("", [for k, v in local.lite_env : "${k}=${v}\n"])
      "k3s-config.yaml"   = yamlencode(local.k3s_config)
      "secrets.yaml"      = module.lite.secrets.yaml
      "lite-00-base.yaml" = join("", [for d in local.box_objects : "---\n${yamlencode(d)}"])
    },
    { for i, name in module.lite.releases.order : format("lite-%02d-%s.yaml", 10 + i, name) => local.helm_charts[name] },
    module.lite.plan.features.tunnel ? { "lite-90-tunnel.yaml" = yamlencode(local.tunnel) } : {},
  )
}

# The plan fails here, before any machine exists, when the box cannot hold what it would run.
resource "terraform_data" "fit" {
  input = { requested = module.lite.plan.requested, allowed = module.lite.plan.allowed, volumes_gi = module.lite.plan.volumes_total_gi }

  lifecycle {
    precondition {
      condition     = length(setsubtract(keys(var.lite), module.lite.setting_keys)) == 0
      error_message = "Unknown lite settings: ${join(", ", sort(tolist(setsubtract(keys(var.lite), module.lite.setting_keys))))}. See install/variables.tf."
    }
    precondition {
      condition     = length(local.fit_problems) == 0
      error_message = "The box does not fit: ${join("; ", local.fit_problems)}. Use a bigger size, a lower runs_per_second, shorter TTLs, or a larger disk (SIZING.md)."
    }
    precondition {
      condition     = length(module.lite.plan.unknown_overrides) == 0
      error_message = "resources names pods Lite does not run: ${join(", ", module.lite.plan.unknown_overrides)}. The plan output's pods lists the names."
    }
    precondition {
      condition     = !local.named_access || local.settings.domain != ""
      error_message = "lite.access = ${local.settings.access} needs lite.domain."
    }
    precondition {
      condition     = local.settings.access != "dns" || can(regex("^[^@\\s]+@[^@\\s]+$", var.acme_email))
      error_message = "lite.access = dns needs acme_email, the address Let's Encrypt registers the certificate to."
    }
    precondition {
      condition     = local.settings.access != "tunnel" || var.tunnel_token != ""
      error_message = "lite.access = tunnel needs the tunnel's token: make up asks for it, make secrets changes it."
    }
    precondition {
      condition     = var.langsmith_license_key != ""
      error_message = "No license key: make up asks for it, or set TF_VAR_langsmith_license_key."
    }
    precondition {
      condition     = length(module.lite.missing_credentials) == 0
      error_message = "lite.stores names a store of your own without its credentials: ${join(", ", module.lite.missing_credentials)}. Put them in box/installs/${local.name}/.secrets.env as STORE_CREDENTIALS={...} (OPERATE.md, Stores of your own)."
    }
    # Without the resolved versions the plan would install each chart's bare line, and a tag such as
    # 1.2.0 for Mission Control that is not a release. make plan resolves them first.
    precondition {
      condition     = var.resolved != null
      error_message = "The chart versions are not resolved: plan with make plan, not terraform directly."
    }
    precondition {
      condition     = var.data_path == "" || try(module.lite.plan.machine.data_disk_gi, null) != null
      error_message = "data_path needs machine.data_disk_gi, the size of that disk, so the plan can check the volumes fit on it."
    }
  }
}
