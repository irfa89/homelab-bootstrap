terraform {
  required_version = "~> 1.17"

  # State in the CNPG database "terraform", schema "github" (doc 17 #5 Step 2). Connection and login
  # come from scripts/tf.sh (PG_CONN_STR, PGUSER, PGPASSWORD) — always run this stack through it.
  backend "pg" {
    schema_name = "github"
  }

  required_providers {
    github = {
      source  = "integrations/github"
      version = "~> 6.13.0"
    }
  }
}
