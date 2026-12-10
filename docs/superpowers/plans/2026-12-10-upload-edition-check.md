# Upload edition check implementation plan

Goal: warn before a new EPUB upload can create a different edition, preserving reading-sync links and saved-upload recovery.

Design approved in chat: compare KOReader native ISBN fields against the linked Readwise product. Warn on conflicting, different, or unavailable ISBNs, with Cancel and Upload anyway. No metadata rewriting or automatic merges. Reuse existing ISBN validation rather than adding a parser or dependency.

Files: readwisebooks_upload.lua handles preflight before upload creation; readwisebooks_sync.lua exposes existing ISBN normalization; main.lua supplies native identifiers and handles confirmation. Tests cover engine behavior and UI cancellation/confirmation. README.md documents limitations.

- [x] Add failing tests for conflicting Will ISBNs, equivalent ISBN-10/13, unavailable metadata, failed lookup, confirmation tied to the inspected file and linked edition, and saved-upload recovery.
- [x] Implement preflight and UI confirmation. Never mutate maps or acknowledgments.
- [x] Run Lua/SQLite suite, syntax and packaging checks; review the full change.

Baseline: 238 tests pass. No dependencies or version bump required. Source snapshots in /private/tmp are used to prepare the isolated worktree patch.

Verification: 245 Lua/SQLite tests passed; packaging test and ZIP build passed; Lua and Python syntax checks passed (Python cache redirected to /private/tmp); git diff --check passed. Independent review found no issues. Actual Will native identifiers and API metadata trigger the warning before any mutation. No release or device installation performed.

Account verification: native Readwise grouping kept original book 1149229 active, marked uploaded edition 10793522 grouped/deleted, retained all 335 original sessions unchanged, and left the complete device sync settings byte-for-byte unchanged. No account data or credentials are stored in this repository.
