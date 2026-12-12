# make render: size s on a box, reached through ssh.
cloud                 = "baremetal"
ssh_host              = "box.example.com"
langsmith_license_key = "render-only"
lite                  = { size = "s", access = "localhost" }
