---
description: Review a HomeCluster pull request without changing it
agent: reviewer
---

Review pull request #$ARGUMENTS.

Read the PR title, description, and diff with `gh pr view $ARGUMENTS` and
`gh pr diff $ARGUMENTS`. Read the working tree for surrounding context (it may
be the base branch or the PR branch, depending on the trigger). Follow
`AGENTS.md`.

Focus on:

- Kubernetes and Flux correctness: Kustomization buildability, HelmRelease
  values, `dependsOn`/health checks, and reconcile ordering
- SOPS/secret handling: no plaintext secrets, no secret values in diffs or logs
- RBAC, Kyverno policy compatibility, resource requests, and security context
- Chart/image version pins and Renovate annotations
- Storage, backup, and data-loss risks
- Consistency with the existing app layout and `kubernetes/flux` conventions

Rules:

- Do not edit files, commit, push, merge, close, or approve anything.
- Post one comment review with
  `gh pr review $ARGUMENTS --comment --body-file -` and a here-document. Do not
  create temporary files.
- Put the marker `<!-- opencode-review -->` at the end of the review body.
- Lead with a one-line verdict, then findings ordered by severity with
  `file:line` references. If there is nothing substantive, say so in one line.
