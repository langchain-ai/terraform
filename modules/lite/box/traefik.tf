# Ingress through k3s's Traefik. localhost and tunnel stay plain HTTP inside the box, which ssh or the
# tunnel encrypts; ip uses Traefik's self-signed certificate, dns Let's Encrypt.
locals {
  ingress_annotations = {
    localhost = { "traefik.ingress.kubernetes.io/router.entrypoints" = "web" }
    tunnel    = { "traefik.ingress.kubernetes.io/router.entrypoints" = "web" }
    ip = {
      "traefik.ingress.kubernetes.io/router.entrypoints" = "websecure"
      "traefik.ingress.kubernetes.io/router.tls"         = "true"
    }
    dns = {
      "traefik.ingress.kubernetes.io/router.entrypoints"      = "websecure"
      "traefik.ingress.kubernetes.io/router.tls"              = "true"
      "traefik.ingress.kubernetes.io/router.tls.certresolver" = "le"
    }
  }[local.settings.access]

  # localhost and tunnel take Traefik's Service off the host's ports; ip and dns keep k3s's servicelb on
  # 80 and 443 and send 80 to 443. Traefik chart 40 (k3s 1.36's) takes the redirect under ports.web.http;
  # make render checks it against the chart k3s bundles, which refused ports.web.redirections.
  https_redirect = { ports = { web = { http = { redirections = { entryPoint = { to = "websecure", scheme = "https", permanent = true } } } } } }
  traefik_values = {
    localhost = { service = { type = "ClusterIP" } }
    tunnel    = { service = { type = "ClusterIP" } }
    ip        = local.https_redirect
    dns = merge(local.https_redirect, {
      certificatesResolvers = { le = { acme = { email = var.acme_email, storage = "/data/acme.json", httpChallenge = { entryPoint = "web" } } } }
      # The account and certificates survive a restart, so Let's Encrypt's rate limit is not spent.
      persistence = { enabled = true, size = "128Mi", storageClass = "local-path-retain" }
    })
  }[local.settings.access]
}

