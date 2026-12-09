# homelab-bootstrap repo settings. Imported 2026-12-09 from the live repo (generate-config-out, cleaned).
# Rulesets / branch protection: Phase 3 (needs the lab-bot GitHub App).
resource "github_repository" "homelab_bootstrap" {
  name       = "homelab-bootstrap"
  visibility = "public"

  has_issues      = true
  has_projects    = true
  has_wiki        = true
  has_discussions = false
  is_template     = false
  archived        = false
  topics          = []

  allow_auto_merge       = false
  allow_forking          = true
  allow_merge_commit     = true
  allow_rebase_merge     = true
  allow_squash_merge     = true
  allow_update_branch    = false
  delete_branch_on_merge = false

  merge_commit_message        = "PR_TITLE"
  merge_commit_title          = "MERGE_MESSAGE"
  squash_merge_commit_message = "COMMIT_MESSAGES"
  squash_merge_commit_title   = "COMMIT_OR_PR_TITLE"
  web_commit_signoff_required = false

  security_and_analysis {
    secret_scanning {
      status = "enabled"
    }
    secret_scanning_push_protection {
      status = "enabled"
    }
  }

  lifecycle {
    prevent_destroy = true
  }
}
