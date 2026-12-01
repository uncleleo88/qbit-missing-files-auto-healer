# Development and version history

## Repository of record

On 2026-11-30, Leo confirmed this repository as the home for additions to the original missing-file repair tool. Keep code, relevant tests, usage instructions, and change notes here.

## Imported repair implementation — 2026-12-01

At Leo's request, the later saved October script replaces the legacy shell implementation. The recovered script was imported byte-for-byte:

- File: `hardlink_missing.sh`.
- Size: 43,744 bytes.
- SHA-256: `1d3d3ffcf49e094e926fb17b6497b7d5f239451a7a1801aa8ebbc8cbfb0bf06d`.
- Linux shell wrapper with embedded Python 3.9+.
- Dry-run by default; `--apply` required for repair.
- Exact-size source checks, narrow encoding fallbacks, ambiguity rejection, locks, and 100% verification before resume.
- Optional Discord results and guarded stale-download-path recovery.

The import is based on the saved source file, not a reconstruction from chat. No behavior was changed within that saved script during this import.

### Validation

- POSIX shell syntax check passed.
- Embedded Python compiled and passed a Python 3.9 grammar check.
- 29 regression tests passed using the real entry point and a local HTTP API fixture.
- Tests cover state transitions, matching/ambiguity, filesystem guards, concurrent invocation, stale-path recovery, and resume decisions.
- The suite is newly added here; it does not represent recovery or a rerun of the earlier, unavailable test files.
- Source review and a scan found no embedded webhook URLs, GitHub tokens, or private keys.

Tests simulate qBittorrent verification from fixture bytes. They are not production verification of media contents or a full qBittorrent/libtorrent compatibility certification.

### Deployment status

The currently installed script has not been fetched or compared. Updating this repository does not change any running container, torrent, or media file. Before deployment, compare the installed file against the above SHA-256 to preserve any newer local edits, back it up, confirm Python is available in the executing container, and update the QUI arguments for `--apply`.

## Previous repository baseline

Commit `3200f8f416848e4b519e889717332684a880f439` (2026-06-16) contained the original 8,937-byte shell script and its 95% resume threshold.

Commit `4f3fe9fced2b4fc545d25d466ff1dff98488c004` (2026-11-30) established the repository workflow and documented the then-pending import. The previous versions remain in Git history.

## Future changes

1. Read the current repository instructions and inspect the deployed version when deployment is part of the task.
2. Use focused commits or branches; preserve source provenance and any newer fixes.
3. Update documentation and QUI invocation examples with behavior changes.
4. Add meaningful regression coverage for file/state/path/resume behavior.
5. Record validation and the source commit. Report deployment separately from publication.

See [CHANGELOG.md](../CHANGELOG.md) for changes by date.
