# Readwise Books for KOReader

Sync your KOReader reading time and finished-book dates to
[Readwise Books](https://readwise.io/books). Includes historical reading statistics,
manual uploads, optional automatic uploads, and book matching by ISBN or metadata.
Automatic uploads and public feed posting are **off by default**.

This is a community plugin, unaffiliated with Readwise or KOReader.
See the [changelog](https://github.com/Kageetai/readwisebooks.koplugin/blob/master/CHANGELOG.md)
for version history.

## Requirements and compatibility

- **KOReader v2026.07.1** is the development target. Earlier versions are unverified.
- Enable KOReader's **Reading statistics** plugin and its recording setting.
- A Readwise account with Books API access and a
  [personal access token](https://readwise.io/access_token).
- Network access while syncing; keep KOReader running and awake.
- Set the device clock correctly and check your Readwise profile timezone before
  importing history. Readwise uses that profile timezone to assign session dates.

Development and earlier device checks used an Android BOOX Palma 2. Kobo, Kindle,
other Android devices, and desktop KOReader are untested. Detecting a model does
not establish compatibility. The Books API is experimental and may change.

## Install or upgrade

1. Download the `readwisebooks-X.Y.Z.zip` asset from the
   [latest GitHub release](https://github.com/Kageetai/readwisebooks.koplugin/releases/latest).
   Earlier releases use the asset name `ReadwiseBooks-X.Y.Z.zip`.
2. Close KOReader. If upgrading, follow the notes below before extracting.
3. Extract the ZIP into KOReader's `plugins/` folder. If the ZIP contains a
   `ReadwiseBooks.koplugin` folder, rename it to `readwisebooks.koplugin`. On a
   case-insensitive filesystem, use an intermediate name for the case change.
4. Confirm the result is `plugins/readwisebooks.koplugin/main.lua`, then restart
   KOReader.

On Android, the plugin directory is commonly `/sdcard/koreader/plugins/`; use your
actual KOReader directory. The ZIP contains the complete runtime plugin and its
license. Tests and desktop dependencies do not belong on the device.

**Upgrading from `ReadwiseBooks.koplugin`:** Move the old folder out of
`plugins/` before extracting. Keep `settings/readwisebooks.lua` and its backup.

**Upgrading from `readwisebook.koplugin`:** With KOReader closed, move the old
plugin folder out of `plugins/`. Before starting the renamed plugin, copy
`settings/readwisebook.lua` to `settings/readwisebooks.lua` and, if present,
`settings/readwisebook.lua.old` to `settings/readwisebooks.lua.old`. If the renamed
plugin already has a settings file, back it up and check which file holds your
latest sync history before replacing anything.

Keep `settings/readwisebooks.lua` and its backup. These files contain your token,
preferences, book mappings, and upload acknowledgments. Deleting them can make
previously uploaded history eligible for import again.

## Creating a release

1. Update the version in `_meta.lua`. The plugin display and ZIP filename use
   this version. Add a nonempty `## Changes in X.Y.Z` section to `CHANGELOG.md`
   and merge the changes into `master`.
2. From the updated `master`, create and push a tag matching that version with
   a lowercase `v` prefix. For example, for version 0.2.21:

   ```sh
   git tag -a v0.2.21 -m "Readwise Books 0.2.21"
   git push origin v0.2.21
   ```

3. Check GitHub Actions for the tagged CI run. After tests pass, it checks the
   metadata and changelog, then creates a draft under GitHub Releases with the
   matching notes and `readwisebooks-X.Y.Z.zip` attached.
4. Download the attached ZIP and test a fresh installation and an upgrade that
   preserves settings on a device. Review the notes, then publish the draft from
   GitHub Releases.

If CI fails, check whether a draft already exists before rerunning. If the
draft exists with a missing ZIP, attach the ZIP built from the same tag before
publishing. After publishing, check the release download while signed out.

## First sync

1. Open **Readwise Books** in KOReader's main menu.
2. Select **Access token**, paste your personal token, and save it.
3. Run **Test connection (read only)** to verify authentication and library access.
4. Choose **Sync now** and select a history range when prompted. Start with
   **Future only (from now)** to try the plugin before importing older reading.
5. Check **Sync status** and use **Resolve books** for entries needing a match.
   Use **Exclude books** to skip titles such as the KOReader Quickstart Guide.

The history picker estimates pending sessions from saved KOReader reading.
Readwise book matching and overlap checks can change how many upload.
To bind manual sync to a gesture, choose **Readwise Books: Sync now** under
**General** in KOReader's action picker.

Manual sync works with Automatic uploads off. Enable **Automatic uploads** if you
want future uploads triggered by KOReader activity.

## Resume from Readwise Books

Turn on **Readwise Books > Check Readwise reading position** to compare the
open book with its linked Readwise book. This is off by default. It works
with Automatic uploads off and uses an existing connection on open, wake,
reconnect, or **Sync now**. Sync once to link a new book first. Excluded
books are skipped.

Choose **Go** to move forward or backward, or **Stay here** to dismiss that
position. Readwise reports a percentage, so different editions and layouts
can land a few pages apart. The plugin skips differences under two percentage
points, positions within the first or last 1%, and repeat offers for the
same position. Readwise can show an older position when local reading is
pending. Check both percentages before jumping.

Accepted jumps split the reading history at the time of navigation. The
pages skipped between sessions contribute no reading progress. Saved jump
times still apply to pending history after you turn position checks off.

## Upload the current EPUB

With an EPUB open, choose **Readwise Books > Upload current EPUB** to send the
file to Readwise Books. The saved token is reused. Files must be DRM-free EPUBs,
between 1 byte and 500 MB. The Books API allows 10 upload starts per hour.
Uploaded EPUBs also appear in Readwise Reader.

The file is hashed and streamed in the background. Keep KOReader running and
awake; the menu changes to **Stop EPUB upload** while work is active. This action
works independently of Automatic uploads and does not require Reading statistics.
It does not upload highlights or change existing reading-sync links or session
acknowledgments. Books without a link continue through normal book resolution.
Before starting a new upload for a linked book, the plugin compares all ISBNs in
KOReader's native book metadata with the linked Readwise edition. Different,
conflicting, or unavailable ISBNs show a warning with **Cancel** and **Upload
anyway**. Cancel creates no upload. Approval applies only to the checked file
and edition; both are checked again before starting. A failed linked-book lookup
holds the upload. Existing saved uploads recover without this preflight.

This reduces edition duplicates but cannot guarantee Readwise's edition matching.
Books without a reading-sync link have no linked edition to compare. Keep native
metadata accurate. If a separate copy is created, use **Group with another book**
in Readwise's book details to merge it with the original.

Selecting **Upload current EPUB** again checks the saved upload first. Ready
uploads report success; processing uploads are checked without another transfer.
An interrupted transfer can resend the same bytes to the same uncompleted upload
slot. An uncertain completion is checked and completed using its original ID.
There is no automatic retry after interruption and no resume from a byte offset.
Fresh uploads require confirmation after a confirmed failure or safely abandoned
slot. Uncertain results stay held. Changed files cannot reuse saved uploads.

Upload records, including temporary signed URLs, are saved in
`settings/readwisebooks.lua`. Keep this file: deleting records can allow duplicate
file uploads. The signed destination currently supported is Readwise's documented
`readwise-assets.s3.amazonaws.com` host. Transfers verify TLS, reject redirects and
proxies, and send no Readwise token to storage. File transfers have a ten-minute
request budget; normal sync requests retain their shorter limits.

Manual EPUB upload was verified on a BOOX Palma 2 on 2026-12-10: the upload
reached ready state, appeared in Reader, matched the existing Books entry, and
preserved the reading-sync link. Interrupted-transfer and cross-device progress
behavior still need live validation.

## Sync behavior

Manual and automatic sync cover all included books within the selected history
range. **Sync status** shows Working, Caught up, or Needs attention, with held books
listed underneath. Tokens from 0.1.x are reused when upgrading.

**Sync now** requests connectivity under KOReader policy, even with Automatic
uploads off. Each run ends with a result message and no automatic retry.
**Retry failed items** retries known failures and reconciles uncertain results.
For uncertain sessions it asks for confirmation before checking and retrying
those absent from a complete Readwise lookup. Authentication errors require
replacing the token first. Ambiguous/overlapping sessions and unmatched uncertain
book creation remain held. There is no unconditional force-resend or automatic
deletion of remote history.

Turning Automatic uploads off stops the current run and preserves pending work.
Local reading and explicit completion capture continue, ready for the next manual
or automatic sync. Completion dates missed by older builds while disabled cannot
be recovered from statistics.

Automatic triggers cover enabling uploads, KOReader startup, opening/closing a
book, resume, reconnect, and marking a book finished. Failed automatic checks may
schedule a retry. Disconnecting or suspending cancels active requests and saves
bookkeeping. With Automatic uploads off, these events do not start uploads.
Android does not keep the plugin executing while KOReader is stopped or asleep.

During-reading uploads are optional: **Upload after page changes**, `0` by default,
counts actual page changes. After the threshold, each change restarts a ten-second
idle delay. Manual sync and closing do not need that threshold.

**Post future sessions to public feed** makes eligible sessions public in
Readwise Books. Only sessions that start after you turn it on can be posted.
Reading that crosses the cutoff and retries of private uploads stay private.
Turning posting off applies to uploads that have yet to start. Existing feed
posts stay published. Turning it back on sets a new cutoff.

## Completion and rereading

Mark a book finished using KOReader's normal status controls. The plugin records
the occurrence time immediately, then waits for document close to let native
statistics finalize the active page. Earlier reading uploads before completion.
Recorded sessions can sync while a book stays on Readwise's Finished shelf.

For an intentional reread, open the book and choose **Start reread** before new
reading. This saves a local read-through boundary. New recorded reading can then
move the remote shelf to Currently reading when **Mark new books as reading**
is enabled. Existing book-level dates are
preserved until a new explicit completion supplies its occurrence date; local
boundaries retain prior read-throughs. This does not provide native Readwise
reread counts. If KOReader freezes finished-book statistics, mark the book as
reading in KOReader and reopen it so native recording resumes.

## Source limits and recovery

New sessions report KOReader's detected device model when it is available and
valid. Vendor and device type are omitted. Unknown models are omitted too.
Timezone metadata is omitted: the Books API uses your Readwise profile timezone.
UTC timestamps preserve the recorded instants. KOReader's current local timezone
is used to split new reconstructed spans at midnight; native statistics do not
record the original timezone or device for each historical span. Imported history
is attributed to the reader performing the import, so copied statistics from
other devices or travel across timezones cannot be attributed precisely.

Device attribution is retained with prepared sessions across restarts. Uncertain
uploads from 0.2.18 and earlier retain the old Palma 2 / Europe/Berlin metadata
only to reconcile or explicitly retry the original upload. Confirmed uploads are
not rewritten or resent by this upgrade.

Durations come from persisted raw `page_stat_data`, including KOReader's idle
caps. The plugin opens the statistics database read-only. It reuses a completed
history scan while SQLite reports the database has stayed unchanged. Session boundaries and
page fractions are reconstructed estimates, not exact original reader positions.
Native unflushed activity can be lost on a crash, as with KOReader itself.
Exact duplicate rows and contained same-page spans count once. Page-zero reading counts as time with zero
progress; the plugin does not invent a numbered-page position for it.

Compatible spans merge without counting gaps as reading. Midnight, layout, book,
completion, reread, and backward page movements split spans. Overlaps, missing
denominators, changed source rows, and uncertain matches remain unsent with an
explanation. Other linkable books can continue.
Historical imports do not infer completion dates or rereads.

The plugin freezes row fingerprints and part boundaries before mutation. Each
confirmed session part is saved separately. A lost response is reconciled by
reading remote sessions; it is not blindly replayed. This reduces duplicates but
is not a server-guaranteed exactly-once protocol. Zero matches stay pending unless
an explicit retry was approved for this run; multiple matches or overlaps always
stay held. Failed lookups never authorize resending.

Credentials, mappings, acknowledgments, manifests, read-throughs, and completion
events live in **`settings/readwisebooks.lua`**, outside the plugin directory.
Keep this file across upgrades: deleting acknowledgments can make history eligible
for re-import. It contains a plaintext token, so protect its backups. Replacing a
token assumes the same account; switching accounts is unsupported.

Requests verify certificate trust and the fixed Readwise hostname, reject
redirects, and retain the 5-second socket / 15-second response budgets and 2 MiB
response cap. A 20-second worker deadline bounds stalls outside those budgets,
including DNS. Each step makes at most one background network request; steps
yield and observe endpoint rate limits. Disable KOReader's HTTP proxy.

There is no highlight or note export or library deletion.
The Books API is experimental. Displayed progress effects need live validation.
Backward movements use separate sessions; the plugin does not send decreasing
fractions within an individual session.

## Device acceptance still required

Host tests do not establish device lifecycle or authenticated-write behavior.
Choose an existing book as your reference for comparing sessions and completion.
**Manual and automatic sync use the same selected history range**.
Use Sync history to choose dates and Exclude books to skip titles.

- Choose Future only, read after that time, close the document, and run Sync now.
  Check that older reading stays absent. Restart and confirm the start date stays fixed.
- Widen the range and sync twice; previously uploaded sessions must not multiply.
- Read offline, close the document, reconnect, and leave KOReader running.
- Check that real reading sessions appear with plausible time and estimated
  fractions and that no feed post was created.
- Run Sync now again and restart KOReader; confirmed sessions must not multiply.
- Turn Automatic uploads off, restart, read more, and run Sync now. Reading must
  upload once, report the result, and leave Automatic uploads off.
- Test suspend/resume and reconnect while reading.
- With position checks on, open a linked book at a different percentage.
  Decline once and wake the reader. Change the remote position, accept the
  next prompt, then read another page. Verify that the uploaded sessions
  end before the jump and restart at the destination.
- Mark a book finished with Automatic uploads off, close it, then run Sync now
  and verify the original completion date.
- Test Start reread separately from merely opening a completed book.
- Compare displayed progress in Readwise; API field support alone does not prove it.

Report errors through [GitHub issues](https://github.com/Kageetai/readwisebooks.koplugin/issues)
and include your KOReader version, device model, and
Sync status error. Do not share your token or settings file. Host tests cannot
establish device lifecycle or live API behavior.

## License

Copyright (C) 2026 Gummy. Licensed under the GNU General Public License, version 3
or (at your option) any later version (**GPL-3.0-or-later**). See [LICENSE](LICENSE).

## Development

GitHub Actions runs `CI / Tests and validation` on pull requests, pushes to
`main`/`master`, version tags, and manual runs. It checks Lua/Python syntax, all Lua tests
(including real SQLite fixtures), ZIP contents and integrity, and whitespace.
The tests use fixtures and real host subprocess/pipe checks, with no Readwise token
or device required. The workflow
downloads pinned LuaJSON and SQLite adapter revisions; LPeg and LuaJIT come
from Ubuntu packages. Device lifecycle checks still require hardware.

```sh
luajit tests/run.lua
python3 tests/package_test.py
python3 scripts/package.py
```

Packaging uses only Python 3's standard library. An optional first argument
selects the output path. By default, the script reads the version from
`_meta.lua` and writes `dist/readwisebooks-X.Y.Z.zip`.

Lua tests need KOReader's LuaJSON library and LPeg. Host verification uses LuaJSON
commit `6ecaf9bea8b121a9ffca5a470a2080298557b55d` and LPeg 1.1.0 outside the repo.
Set `LUA_PATH` and `LUA_CPATH` when these are not installed globally. Optional real
SQLite coverage uses the upstream `lua-ljsqlite3/init.lua` file specified with
`READWISEBOOKS_SQLITE_MODULE`; it creates only a temporary fixture database.

The ZIP is built from an explicit source allowlist and excludes local settings,
credentials, tests, and development dependencies. Design: PLAN.md; REST coverage:
REST_API.md; implementation/review record: IMPLEMENTATION.md.
