# The whole tailnet policy file. Edit policy.hujson, not the admin console.
# No overwrite_existing_content: the resource must be imported (imports.tf), so Terraform can
# never silently replace a policy it has not read.
resource "tailscale_acl" "policy" {
  acl = file("${path.module}/policy.hujson")
}
