# make render: size xs on a box, observability and Mission Control off, TTLs set.
cloud                 = "baremetal"
ssh_host              = "box.example.com"
langsmith_license_key = "render-only"
lite                  = { size = "xs", short_ttl_days = 7, long_ttl_days = 14 }
