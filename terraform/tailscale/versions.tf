terraform {
  required_version = "~> 1.17"

  required_providers {
    tailscale = {
      source = "tailscale/tailscale"
      # 0.x: a minor bump may break, so allow patch releases only.
      version = "~> 0.30.0"
    }
  }
}
