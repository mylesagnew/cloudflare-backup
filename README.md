<p align="center">
  <img src="https://raw.githubusercontent.com/mylesagnew/cloudflare-backup/main/cloudflare-backup.png" alt="Cloudflare Backup" width="600"/>
</p>

# Cloudflare Backup

[![CI](https://github.com/mylesagnew/cloudflare-backup/actions/workflows/ci.yml/badge.svg)](https://github.com/mylesagnew/cloudflare-backup/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/mylesagnew/cloudflare-backup)](https://github.com/mylesagnew/cloudflare-backup/releases/latest)
[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)
![Bash 3.2+](https://img.shields.io/badge/bash-3.2%2B-4EAA25?logo=gnu-bash&logoColor=white)

Back up the DNS for **every zone in your Cloudflare account** to plain BIND zone files. It's one Bash script with only `curl` and `jq` as dependencies, it uses a read-only API token, and it's built to run from cron.

If someone deletes a record, an import goes wrong, or you lose access to the account, you have a dated copy of every zone that you can read, diff, or re-import.

- Exports all zones the token can see, handling pagination
- One timestamp per run, so a run's files form a consistent set: `example.com_20261207_020000.txt`
- **Read-only.** Nothing is ever written to Cloudflare.
- **The token never appears in the process list,** and exports are owner-only (`0600`)
- **Exit codes cron can act on.** A run that misses even one zone exits non-zero
- Optional retention (`--keep-days`) that never deletes old backups after a failed run
- Runs on Linux and stock macOS (bash 3.2)

---

## Quick start

```bash
git clone https://github.com/mylesagnew/cloudflare-backup.git
cd cloudflare-backup
cp .env.example .env && chmod 600 .env    # then put your token in .env
./cf-dns-backup.sh --list                 # check the token: lists zones, writes nothing
./cf-dns-backup.sh                        # back up every zone to ./domains/
```

## Requirements

| Tool | Purpose | Install |
|---|---|---|
| `bash` 3.2+ | Runtime | Already on Linux and macOS |
| `curl` | Cloudflare API calls | Usually already installed |
| `jq` | JSON parsing | `brew install jq` · `sudo apt-get install jq` · `sudo dnf install jq` |

## Create the API token

Cloudflare Dashboard → **My Profile → API Tokens → Create Token → Create Custom Token**

- **Permissions** (read only; don't grant Edit):
  - **Zone → Zone → Read**
  - **Zone → DNS → Read**
- **Zone Resources:** Include → All zones, or only the zones you want backed up
- Recommended: **Client IP Address Filtering** to your backup host, plus a TTL you'll remember to renew

![Cloudflare API Token Permissions](cloudflare-screenshot.png)

Never use the Global API Key. The script refuses anything that doesn't look like an API token.

## Usage

```text
./cf-dns-backup.sh [options]

  -o, --output DIR     Where to write the exports (default: domains)
      --env-file FILE  Read CLOUDFLARE_API_TOKEN from this file (default: .env)
      --keep-days N    After a fully successful run, delete exports older than N days
      --list           List the zones the token can read, then exit (writes nothing)
  -q, --quiet          Print only warnings and errors (good for cron mail)
  -h, --help           Show this help
  -V, --version        Show the version
```

**Where the token comes from:** the `CLOUDFLARE_API_TOKEN` environment variable if it's set, otherwise the env file. Relative paths (`domains`, `.env`) are relative to the script's own folder, so cron and interactive runs behave the same.

### Example output

```text
$ ./cf-dns-backup.sh
[2026-12-07 02:00:01] Using token from .env
[2026-12-07 02:00:01] Getting the zone list from Cloudflare
[2026-12-07 02:00:02] Found 2 zone(s).
[2026-12-07 02:00:02] Exported example.com -> domains/example.com_20261207_020002.txt
[2026-12-07 02:00:03] Exported example.org -> domains/example.org_20261207_020002.txt
[2026-12-07 02:00:03] Done: exported 2 zone(s) to domains/
```

### Exit codes

| Code | Meaning | What to do |
|---|---|---|
| `0` | Every zone exported | — |
| `1` | Could not start: no token, bad token, missing `jq`, network down, zone list rejected | Read the error; usually token permissions |
| `2` | Bad option | See `--help` |
| `3` | Some zones failed; the rest were written | Check the named zones; old backups were kept |

## Run it on a schedule

**cron**, daily at 02:00, keeping 90 days. With `--quiet`, cron only emails you when something goes wrong:

```cron
0 2 * * * /opt/cloudflare-backup/cf-dns-backup.sh --quiet --keep-days 90
```

**systemd**: keep the token out of files entirely by passing it as an environment variable from a root-only drop-in:

```ini
# /etc/systemd/system/cf-dns-backup.service
[Service]
Type=oneshot
User=backup
ExecStart=/opt/cloudflare-backup/cf-dns-backup.sh --quiet --keep-days 90
# Root-owned, chmod 600, one line: CLOUDFLARE_API_TOKEN=...
EnvironmentFile=/etc/cf-dns-backup.env
```

Pair it with a `.timer` unit (`OnCalendar=daily`). systemd marks the run failed on any non-zero exit, so your monitoring sees partial failures as well as total ones.

## Restore

Each export is a standard BIND zone file. To restore a zone, open it in the Cloudflare dashboard and go to **DNS → Records → Import and Export → Import**, then upload the file. Cloudflare adds the records; it doesn't delete existing ones, so review the zone afterwards. To see what changed between two backups:

```bash
diff domains/example.com_20261206_020000.txt domains/example.com_20261207_020000.txt
```

## Security considerations

DNS exports are a map of your infrastructure, internal hostnames included. The script treats them, and the token, accordingly.

| Risk | What the script does |
|---|---|
| Token readable by other users via `ps` | Sent to curl on stdin (`curl --config -`), never as an argument |
| `.env` containing code | Parsed for one key, never `source`d |
| Loose `.env` permissions | Warns if group or others can read it |
| Token that would alter curl's config | Must match `[A-Za-z0-9_-]{20,}` before use |
| HTTPS downgrade | `--proto =https --tlsv1.2` on every request |
| Unexpected zone name or ID from the API | IDs must be 32 hex characters and names plain hostnames, so `../` cannot escape the output folder |
| Exports readable by others | `umask 077`: files are `0600`, and a new output folder is `0700` |
| Half-written or bogus backups | Written to a temp file and renamed; an empty, JSON or HTML body is rejected |
| A silent failure in cron | Non-zero exit if any zone fails; retention is skipped on that run |
| A hung API call | 15 s connect timeout, 120 s maximum, 3 retries (including 429 and 5xx) |

**What is left to you:** the security of the host that runs it, where the backups end up (encrypt them if they leave the host), and rotating the token. If the token leaks, it can read your zones but not change them. Revoke it in the dashboard.

Report vulnerabilities privately; see [SECURITY.md](SECURITY.md).

## Upgrading from 0.1.0

- Runs that miss a zone now exit `3` instead of `0`. If something wrapped the script and ignored failures, it will start seeing them, which is the point.
- `.env` is no longer sourced. `CLOUDFLARE_API_TOKEN=...`, `export CLOUDFLARE_API_TOKEN=...` and quoted values all still work; other shell code in `.env` is ignored.
- All files from one run now share one timestamp.

## Development

```bash
shellcheck -x cf-dns-backup.sh tests/backup.bats tests/helpers/curl
bats tests/
```

The tests replace `curl` with a stub (`tests/helpers/curl`) that serves fixtures and records its arguments, so they need no token and make no network calls. CI runs them on Ubuntu (bash 5) and macOS (bash 3.2). See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

[GPL-3.0](LICENSE) © Myles Agnew
