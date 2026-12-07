# Contributing

Thanks for helping. This is a small backup script that people run unattended,
so the bar is **simple, readable, and safe with a real token**.

## Ground rules

- One Bash script; dependencies stay at `curl` and `jq`.
- It must run on **bash 3.2** (stock macOS): no associative arrays, `mapfile`,
  `${var,,}`, or `readonly` arrays, and guard empty-array expansions.
- The token never goes on a command line, into a log, or into an error message.
- Read-only against Cloudflare. A change that writes to the API is out of scope.
- Any failure must show up in the exit code. Never turn a failure into exit 0.
- New behaviour needs a Bats test. New flags need a line in `--help` and the README.

## Before you open a pull request

```bash
shellcheck -x cf-dns-backup.sh tests/backup.bats tests/helpers/curl   # must be clean
bats tests/                                                             # must pass
```

Install the tools with `apt-get install shellcheck bats` or
`brew install shellcheck bats-core`. The tests use a fake `curl`
(`tests/helpers/curl`), so they need no token and no network.

If your change touches the API calls, please also run it once against a real
account with a read-only token, and say so in the PR.

## Commits

Small, focused commits. Add your change under `[Unreleased]` in `CHANGELOG.md`.
