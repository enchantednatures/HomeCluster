---
description: Fix a HomeCluster issue and open a draft pull request
agent: build
---

Fix issue #$ARGUMENTS.

1. Read the issue and its comments with
   `gh issue view $ARGUMENTS --comments`.
2. Read `AGENTS.md` and the relevant app/operator documentation.
3. Determine the default branch with
   `gh repo view --json defaultBranchRef -q .defaultBranchRef.name` and create
   `opencode/fix-$ARGUMENTS-<short-kebab-slug>` from `origin/<default-branch>`.
4. Implement a focused fix. Follow the YAML style and never commit plaintext
   secrets; if a SOPS secret must change, stop and explain.
5. Validate with the repository tools:
   - `make kubernetes-kubeconform`
   - `yamllint -c .github/yamllint.config.yaml kubernetes/`
   - `make flate-test` if `flate` and the SOPS age key are available
   - `git diff --check`
6. Commit with `fix: ...` and open a draft pull request whose body includes
   `Closes #$ARGUMENTS`, a summary, validation, and risks.
7. Never push to the default branch, force-push, merge, or close anything. If
   the issue is not actionable, comment on it with your findings instead of
   opening a PR.
