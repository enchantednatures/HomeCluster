# OpenCode AI Workflows

This repository runs the OpenCode CLI on the `homecluster-runner` ARC scale set
inside the cluster. The workflow supports manual reviews, feature/fix PRs,
automatic PR review, and `/oc` comments.

## Prerequisites

- The `homecluster-runner` ARC scale set is deployed from
  `kubernetes/apps/actions-runner-system/runners/app/homecluster-runner.yaml`.
- Repository secrets:
  - `OPENCODE_API_KEY` — OpenCode Go key for `deepseek-v4.1-flash`.
  - `OPENCODE_GITHUB_TOKEN` — fine-grained PAT with Contents, Pull requests, and
    Issues read/write for this repository. The PAT triggers normal CI on PRs
    created by the agent.
- Until both secrets are set, the jobs no-op with a notice rather than failing.

## Triggers

- **Actions → OpenCode → Run workflow**: `review-pr`, `implement-feature`, or
  `fix-issue` with a PR number, issue number, or feature description.
- **Automatic review** on same-repo PRs (`opened`, `synchronize`, `reopened`,
  `ready_for_review`). Drafts, forks, `opencode/*` branches, and PRs labeled
  `no-ai-review` are skipped. Set `OPENCODE_AUTO_REVIEW=false` to disable it.
- **Comments**: `/oc` or `/opencode` on a PR, review thread, or issue. Only
  owners, members, and collaborators can trigger write runs; write comments are
  limited to same-repo PRs.

## Templates

- `review-pr` — read-only review of a PR; posts one `gh pr review` comment.
- `implement-feature` — creates a branch, implements the change, validates,
  pushes, and opens a draft PR.
- `fix-issue` — reads an issue, fixes it, validates, and opens a draft PR with
  `Closes #N`.

The commands live in `.opencode/commands/`; the reviewer agent is
`.opencode/agents/reviewer.md`. The CI wrapper is
`scripts/opencode-command.sh` (it expands `$ARGUMENTS`; `opencode run` does not
expand slash commands).

## Validation performed by the agent

The write jobs install the repository tools (`make workstation-generic-linux`,
`make flate-install`, `yamllint`) before running OpenCode. The templates ask the
agent to run:

- `make kubernetes-kubeconform`
- `yamllint -c .github/yamllint.config.yaml kubernetes/`
- `make flate-test` when `flate` and the SOPS age key are available
- `git diff --check`

## Secrets and safety

- Never commit plaintext secrets; SOPS files must stay encrypted. If a change
  needs a secret, the agent is instructed to stop and explain.
- Review jobs use `GITHUB_TOKEN` with read-only contents; they can comment but
  cannot push. Write jobs use `OPENCODE_GITHUB_TOKEN`.
- The AI opens draft PRs. Branch protection on `main` is the hard guard.
- `OPENCODE_API_KEY` is available to the agent process; keep write triggers
  maintainer-only and use a scoped PAT.

## Local use

The same templates work in the TUI:

```text
/review-pr 236
/implement-feature add a runner priority class
/fix-issue 42
```

Preview the CI prompt:

```bash
bash scripts/opencode-command.sh --print review-pr 236
```

## Troubleshooting

| Symptom | Check |
|---|---|
| Job queued forever | `homecluster-runner` ScaleSet exists and its listener is registered: `kubectl get autoscalingrunnersets -n actions-runner-system`. |
| No-op notice | Set `OPENCODE_API_KEY` and `OPENCODE_GITHUB_TOKEN`. |
| `kubeconform: command not found` | The tools step installs into `.bin`; check `make workstation-generic-linux`. |
| SOPS/flate failure | The runner does not have your age key; skip `flate-test` or configure `SOPS_AGE_KEY_FILE`. |
| PR not created | Check the PAT scopes and the `opencode` log for the failed validation. |
