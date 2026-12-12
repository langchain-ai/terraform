# make render: size m on a box, HTTPS on its address with Traefik's self-signed certificate.
cloud                 = "baremetal"
ssh_host              = "box.example.com"
langsmith_license_key = "render-only"
lite                  = { size = "m", access = "ip" }
