terraform {
  required_version = "~> 1.17"

  # State in the CNPG database "terraform", schema "tailscale" (doc 17 #5 Step 2). Connection and login
  # come from scripts/tf.sh (PG_CONN_STR, PGUSER, PGPASSWORD) — always run this stack through it.
  backend "pg" {
    schema_name = "tailscale"
  }

  required_providers {
    tailscale = {
      source = "tailscale/tailscale"
      # 0.x: a minor bump may break, so allow patch releases only.
      version = "~> 0.30.0"
    }
  }
}
