# Changelog

## 2026-12-01

- Imported the later saved Python-based repair script, replacing the original shell implementation.
- Preserved the recovered 43,744-byte script exactly (SHA-256 `1d3d3ffcf49e094e926fb17b6497b7d5f239451a7a1801aa8ebbc8cbfb0bf06d`).
- Added 29 local regression tests for repair behavior and failure handling.
- Updated setup, configuration, logs, hardlink limitations, path-recovery behavior, and QUI usage.
- Documented the migration to dry-run by default, explicit `--apply`, and 100% verification before resume.
- No live deployment was performed.

## 2026-11-30

- Established this repository as the home for future missing-file repair additions.
- Added agent instructions and development notes.
- Documented the version gap between the original repository script and the later saved implementation.
