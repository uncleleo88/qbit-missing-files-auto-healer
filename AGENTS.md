# Agent instructions

## Canonical repository

Use https://github.com/uncleleo88/qbit-missing-files-auto-healer for all additions to the missing-file repair tool: code, tests, documentation, and change history.

Read README.md and docs/DEVELOPMENT.md before changing the repair script. The script currently on main is the original shell implementation; later repair work exists outside this repository and must be reconciled before new behavior is built on top of it.

## Working with Leo

- Explain each command you ask Leo to run: what it does, where to run it, and whether it changes anything.
- Keep code changes focused and describe the problem, resulting behavior, validation, and remaining limitations.
- Base changes on the current repository and verified source files, not reconstructed code from chat summaries.
- Commit changes to this repository and give the resulting commit or pull-request link. Preserve existing history.
- Keep operational notes with the code. Record pending work separately from completed and tested behavior.
- Do not treat a GitHub commit as proof that the deployed script has been updated.

## Repair requirements

These requirements guide future changes; they are not a claim about the legacy script's current behavior.

- Prefer dry-run behavior by default and explicit apply for mutation.
- Do not overwrite existing media or delete source files.
- Confirm the torrent is stopped before changing its files or storage settings.
- Require a completed, successful hash recheck before automatic resume; do not retain the legacy 95% resume threshold.
- Preserve an originally stopped torrent's state, and leave failed or uncertain repairs stopped.
- Never choose a source using size alone. Keep filename matching narrow, require exact size, and reject ambiguous fallback candidates.
- Respect same-filesystem hardlink constraints, path mappings, symlinks, and concurrent repair attempts.
- Remember that hardlinks share contents: downloading or retagging through one path can modify the library copy.

## Validation and public-repository hygiene

- Use local fixtures or a mock API to test behavior that changes torrent state, paths, hardlinks, or resume decisions.
- Use syntax checks and documentation review for documentation-only changes; do not run a repair against a live torrent just to validate a docs change.
- Keep credentials, webhook URLs, API tokens, raw private logs, and local runtime state out of this public repository.
- Check recovered scripts for secrets before committing them. Use environment variables and clearly labeled examples for configuration.
