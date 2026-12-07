# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses
[Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.2.0] - 2026-12-07

### Security

- The API token is passed to curl on stdin (`--config -`) instead of as a
  `-H` argument, so other local users can no longer read it with `ps`.
- `.env` is parsed for `CLOUDFLARE_API_TOKEN` only and never sourced, so it
  cannot run code. A warning is printed if group or others can read it.
- The token must match Cloudflare's token format before use. This rejects the
  Global API Key, and stops a quote or newline from changing curl's config.
- Zone IDs and names from the API are validated before they are used in URLs
  or file paths, so nothing can be written outside the output folder.
- Exports are created owner-only (`umask 077`).
- HTTPS-only requests (TLS 1.2+), with timeouts and retries for 429 and 5xx.

### Fixed

- A run where any zone failed exited 0; it now exits 3 (exit 1 if it could not
  start at all), so cron and systemd can tell.
- An account with no zones crashed on an empty entry; it now exits 0 cleanly.
- Exports are written to a temporary file and renamed, so a failure never
  leaves a half-written backup. Empty, JSON or HTML bodies are rejected.
- `printf` replaces `echo` for zone data, which echo could change.

### Added

- `--output`, `--env-file`, `--keep-days`, `--list`, `--quiet`, `--help`, `--version`.
- `CLOUDFLARE_API_TOKEN` can come from the environment (systemd, CI secrets).
- One timestamp per run, so a run's files form a set.
- 24 Bats tests with a curl stub (no network); CI on Ubuntu and macOS (bash 3.2).
- Dependabot for GitHub Actions, CONTRIBUTING.md, CHANGELOG.md, .editorconfig.

## [0.1.0] - 2026-10-13

- API token authentication, `.env` config, cron-safe working directory,
  ShellCheck CI and SECURITY.md.
