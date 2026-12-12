#------------------------------------------------------------------------------
# One Lite talks to no cloud and no cluster: it is data a shape installs. Its credentials are generated
# here, so random is its one provider.
#------------------------------------------------------------------------------

terraform {
  required_version = ">= 1.12.0"

  required_providers {
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}
