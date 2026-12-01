# Agent workflow notes

Read when committing with skills or waiting on a Greptile review.

## Use fully qualified skill names for commit


Always use `commit-commands:commit` (fully qualified) when invoking the commit skill. The bare name `commit` fails with "Unknown skill: commit".

**Why:** Skills are namespaced under their plugin. Claude Code requires the `plugin:skill` format. The bare name doesn't resolve.

**How to apply:** Any time you need to commit, use `Skill("commit-commands:commit")`. Same pattern for other commit-commands skills: `commit-commands:commit-push-pr`, `commit-commands:clean_gone`, etc.

## Greptile MCP plugin fails for HomeClaw


The Greptile MCP plugin (`mcp__plugin_greptile_greptile__get_merge_request` etc.) does not work for HomeClaw. It returns "Repository not found: omarshahine/HomeClaw on github". The Greptile GitHub App *does* review PRs successfully (as a check), but the MCP tools can't query it.

**Why:** The repo may not be indexed in Greptile's system, or the MCP token doesn't have access. The GitHub App integration works independently.

**How to apply:** When waiting for Greptile reviews on HomeClaw PRs, skip the MCP plugin entirely. Poll with `gh pr checks` for completion, then fetch comments via `gh api repos/omarshahine/HomeClaw/pulls/{n}/comments` and `gh api repos/omarshahine/HomeClaw/issues/{n}/comments`.
