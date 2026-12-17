# main can't be force-pushed or deleted (audit A6, first half). A push to main is a deploy: rewritten history
# could silently take the cluster back to an old state, and a deleted main would leave Argo CD without a source.
# Normal pushes and `git revert` keep working. No bypass, not even for the owner: for the rare real need, set
# enforcement to "disabled" here, apply, do it, set it back.
# Phase 3 adds required pull requests + checks, with a bypass for the lab-bot GitHub App only.
resource "github_repository_ruleset" "main" {
  name        = "main"
  repository  = github_repository.homelab_bootstrap.name
  target      = "branch"
  enforcement = "active"

  conditions {
    ref_name {
      include = ["~DEFAULT_BRANCH"]
      exclude = []
    }
  }

  rules {
    deletion         = true
    non_fast_forward = true
  }
}
