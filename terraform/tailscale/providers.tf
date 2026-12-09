# Credentials come only from the environment, never from this file:
#   TAILSCALE_OAUTH_CLIENT_ID, TAILSCALE_OAUTH_CLIENT_SECRET, TAILSCALE_TAILNET=-
# They live in creds.sops.env:  sops exec-env creds.sops.env 'terraform plan'
provider "tailscale" {}
