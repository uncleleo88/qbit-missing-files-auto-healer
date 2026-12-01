# qBittorrent Missing Files Auto-Healer

Repair missing selected torrent files using data already available on the same filesystem. The script creates hardlinks, asks qBittorrent to verify the torrent, and resumes only after a successful 100% recheck when the torrent was not originally stopped.

This repository is the home for code, tests, documentation, and future additions. See [development notes](docs/DEVELOPMENT.md), [change history](CHANGELOG.md), and [agent instructions](AGENTS.md).

## Upgrading from the original shell script

The current script is the later Python-based implementation, with the same shell filename and four positional arguments.

- **Dry-run is now the default.** Add `--apply` to a QUI invocation that should actually repair files.
- **Python 3.9 or newer must exist inside the container running the script.** The script does not install dependencies.
- Automatic resume requires a verified **100%**, replacing the old 95% threshold.
- Logs now go under `/scripts/logs` by default.
- No detached background watcher is used. The process waits for verification; stopping the container interrupts it.
- Configuration uses environment variables or CLI options rather than the original `SEARCH_DIR` / `qbit_url` shell variables.

Updating GitHub does not update an installed script. Back up and compare the deployed copy before replacing it, and update the QUI arguments at the same time. The latest deployed copy has not been inspected as part of this import.

## Requirements

- Linux, a POSIX shell, and Python 3.9+ with its standard library (`ssl`, `urllib.request`, and `fcntl`).
- Access to the qBittorrent WebUI API from the script's container.
- The source files and destination must be visible there, with permission to read sources, create destination links, and write logs.
- Hardlink sources and destinations must be on the same filesystem. Separate Docker mount boundaries can also prevent hardlinks.
- Storage mounts must be ready before a repair runs.

The API client selects stop/start endpoints for qBittorrent 5.x and pause/resume endpoints for 4.x. The automated suite covers the 5.2.4 and 4.5.5 API conventions with a local fixture; it does not certify every server version.

On the Docker host, this command checks Python and required modules **inside QUI**, without modifying torrents or installing anything:

```sh
docker exec qui python3 -c "import ssl, urllib.request, fcntl; print('Python ready')"
```

If Python is missing, make it part of the container's persistent image or verified startup configuration. An interactive installation alone can be lost when the container is recreated.

## QUI configuration

Mount the script into the QUI container, for example at `/scripts/hardlink_missing.sh`, and make it executable.

Set the external program to:

```text
/scripts/hardlink_missing.sh
```

Start with these arguments to inspect a plan:

```text
"{name}" "{save_path}" "{progress}" "{hash}"
```

For actual repairs, use:

```text
"{name}" "{save_path}" "{progress}" "{hash}" --apply
```

Add `--keep-stopped` if a successful repair should remain stopped. Set `HL_SEARCH_ROOT` in the container or append `--search-root /your/source/root` to match your mounts.

The [QUI automation example](qui-automations.json) selects torrents with missing files. Its `programId: 2` is installation-specific: use the ID of your configured repair program. The JSON does not define the program's executable or arguments; configure those in QUI separately.

## Manual dry run

Run this in the environment that can see the media and reach the API. Replace the example paths, URL, and hash first. It reads the API and scans sources, and writes logs/lock files; it does not change media or torrent settings.

```sh
sh ./hardlink_missing.sh \
  "Example Release" "/mnt/library/torrents/complete/qbit-0" 0 \
  "<torrent-hash>" \
  --search-root "/mnt/library/torrents/complete" \
  --url "http://qbit-0:9000" \
  --log-dir "./repair-logs"
```

Append `--apply` to the same command after reviewing its plan. The `progress` positional argument is accepted for compatibility; the live API is authoritative.

To display all options without making an API request, run this from the repository directory:

```sh
sh ./hardlink_missing.sh --help
```

## Configuration

| Variable | CLI option | Meaning/default |
| --- | --- | --- |
| `HL_SEARCH_ROOT` | `--search-root` | Recursive source-search root. Default: `/mnt/truenas-1/hdd01/library/torrents/complete`; change it for your deployment. |
| `HL_LOG_DIR` | `--log-dir` | Log and lock directory; default `/scripts/logs`. |
| `QBIT_URL` | `--url` | API base URL. Without it, exactly one `qbit-N` path component must identify `http://qbit-N:9000+N`. For example, `qbit-3` uses port 9003. |
| `QBIT_USERNAME`, `QBIT_PASSWORD` | — | Optional API credentials; set both together. No embedded credentials in the URL. |
| `HL_PATH_MAPS` | — | JSON object mapping qBittorrent paths to paths visible inside the script container. |
| — | `--timeout` | Recheck wait limit in seconds; default 43200 (12 hours). |
| — | `--poll` | Poll interval in seconds; default 2. |
| — | `--apply` | Apply the repair plan. Omission means dry-run. |
| — | `--keep-stopped` | Suppress automatic resume after successful verification. |

The supplied save path maps the API save path to the local container. Use `HL_PATH_MAPS` when additional storage roots differ, for example:

```text
HL_PATH_MAPS={"/qbit/incomplete":"/media/incomplete"}
```

## Repair behavior and limits

1. Read live torrent paths, selected files, and stopped state. A stopped torrent can still display `missingFiles`; the script also queries the stopped/paused API filter.
2. Build a complete plan before making changes. Missing sources, size conflicts, or ambiguous fallback candidates abort the plan.
3. Prefer exact, case-sensitive basenames with exact byte sizes. A narrow fallback recognizes UTF-8 misread as Latin-1 and control characters replaced by underscores. Multiple fallback paths must identify the same inode; arbitrary fuzzy or size-only matching is not used.
4. Confirm the torrent is stopped and verify its file list and storage have not changed during planning.
5. Create only missing files. Existing files are never overwritten. Source symlinks are skipped, symlink destination parents are rejected, and new links are checked for matching inodes.
6. Request a recheck, observe checking, and require completed selected files, overall progress of 100%, and zero bytes remaining before requesting resume.

A matching size does not prove matching content. If verification fails or cannot be observed, the script does not request resume. Failures during preflight make no media or torrent-state changes; failures after stopping do not trigger an automatic restart. Repairs that create some links before a later failure leave those links in place for inspection.

Per-torrent locks reject duplicate repairs; a shared scan/link lock serializes filesystem work. Other programs can still alter media or torrent settings, so avoid conflicting automation while repairing.

### Stale incomplete paths

When every selected file already exists at the final save path and no torrent payload exists at the old download path, the script can recover the stale storage reference. It stops the torrent, switches it to Manual management, sets its download path to its existing final save path, confirms the paths, then rechecks.

**Those management/path settings remain changed**, including if a later step fails. If payload exists in both old and final locations, automatic merging is refused.

### Hardlinks and altered media

Hardlinks share file contents. Editing tags or downloading through one linked path can change the music-library or cross-seed data too. Deleting just one hardlink does not delete the other links.

The tool cannot reconstruct original torrent bytes from an altered copy, restore deleted data without another source, fix an unavailable mount, or bypass cross-filesystem hardlink restrictions. Do not manually resume partially verified hardlinked data without understanding what will be overwritten.

## Logs and optional Discord notifications

Detailed logs: `/scripts/logs/hardlink/<timestamp>-<hash>-<pid>.log`.

Daily summaries: `/scripts/logs/hardlink_summary_YYYY-MM-DD.log`.

Successful results are `DRY_RUN_OK`, `VERIFIED_STOPPED`, or `VERIFIED_RESUMED`. Failures return a nonzero exit code and record a reason.

For optional Discord results, store a webhook in `/scripts/discord_webhook.url`, or set `DISCORD_WEBHOOK_URL` / `DISCORD_WEBHOOK_FILE`. Keep it out of Git. Apply runs send one final result; dry runs are silent. Notification failures do not change the repair result.

This optional command runs inside QUI and sends a test message to the configured webhook without accessing the qBittorrent API:

```sh
docker exec qui /scripts/hardlink_missing.sh --test-discord
```

## Tests

From the repository directory, this runs the script against a temporary local API fixture and temporary files. It does not use your live server, trackers, or Discord:

```sh
python3 -m unittest discover -s tests -v
```

The tests cover dry runs, hardlink creation, stopped-state preservation, 95% and failed rechecks, encoding variants and ambiguity, source/destination safety, concurrent repairs, changed paths/file lists, and stale-path recovery. Verification is simulated with fixture bytes; a real qBittorrent hash recheck remains required for production data.

## Acknowledgments

This project grew out of recovering cross-seeding torrents stranded after category and storage changes. Its implementation and documentation were developed with LLM assistance. The original shell implementation remains available in Git history.
