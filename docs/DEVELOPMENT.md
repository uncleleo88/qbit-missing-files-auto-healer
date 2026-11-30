# Development and version reconciliation

## Repository of record

On 2026-11-30, Leo confirmed this repository as the home for additions to the original missing-file repair tool.

Keep repair code, relevant tests, usage documentation, and change notes here. Future downloadable scripts should identify their source commit so they can be compared with the installed copy.

## Verified repository baseline

Before this documentation update, main was at commit `3200f8f416848e4b519e889717332684a880f439` (2026-06-16).

That revision contains:

- `hardlink_missing.sh`: the original 8,937-byte shell script.
- `README.md`: documentation for that original implementation.
- `qui-automations.json`: an automation example with an installation-specific program ID.

The legacy script resumes at 95% and does not contain the later Python-based repair implementation.

## Later saved revision

A later `hardlink_missing.sh` from the October repair work was recovered and inspected on 2026-11-30:

- Size: 43,744 bytes.
- SHA-256: `1d3d3ffcf49e094e926fb17b6497b7d5f239451a7a1801aa8ebbc8cbfb0bf06d`.
- Shell wrapper with embedded Python.
- Declared behavior includes dry-run by default, explicit `--apply`, exact-size source checks, narrow filename-encoding fallbacks, ambiguity rejection, stopping/rechecking before resume, locking, and optional Discord results.

This saved revision has not yet been imported into main or compared with the current deployed script. Its current deployment and production outcomes are not verified. The original README should not be used as instructions for that newer revision.

## Next code update

1. Obtain and identify the current deployed script, including its SHA-256.
2. Compare it with the saved October revision and the repository baseline; preserve any newer fixes.
3. Import the reconciled implementation and its available tests on a focused branch.
4. Update the README and QUI invocation together, including Python availability and the dry-run/apply distinction.
5. Verify failure handling, encoding ambiguity, and resume decisions using fixtures or a mock API.
6. Record the exact commit and validation results. Deployment is a separate action whose result must be verified.

## Change notes

### 2026-11-30

- Established this existing repository as the canonical home for future additions.
- Added AGENTS.md with collaboration, validation, and repair requirements.
- Documented the gap between the legacy repository script and the later saved revision.
- No repair-code or automation behavior changed in this update.
