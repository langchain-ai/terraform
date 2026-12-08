# make render: size l on a box, HTTPS on a name with Let's Encrypt, the retention and payload knobs moved.
cloud                 = "baremetal"
ssh_host              = "box.example.com"
acme_email            = "ops@example.com"
langsmith_license_key = "render-only"
lite = {
  size            = "l"
  access          = "dns"
  domain          = "langsmith.example.com"
  short_ttl_days  = 7
  long_ttl_days   = 90
  max_payload_mb  = 50
  code_evaluators = true
}
