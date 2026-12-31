# Changelog

## Changes in 0.2.27

- Enable **Readwise Books > Check Readwise reading position** to compare the
  open book with its linked Readwise Books position. This is off by default
  and works with automatic uploads off.
- Choose **Go** or **Stay here** when the positions differ. Accepted jumps
  split reading sessions so skipped pages add no reading progress.

## Changes in 0.2.26

- Show estimated pending session counts for each sync history range.
- Add **Readwise Books: Sync now** to KOReader's bindable actions.
- Add optional public feed posting for future reading. Posting is off by default.
  Historical sessions and retries of private uploads stay private.

## Changes in 0.2.25

- Read ISBNs from KOReader's native document metadata instead of its filtered
  display properties. Upload warnings now show actual EPUB ISBNs and detect
  edition mismatches correctly. Current-book sync metadata uses the same source.
- Keep cancellation, saved-upload recovery, and existing reading-sync links
  unchanged. Add regression coverage matching KOReader's metadata layout.

## Changes in 0.2.24

- Warn before a new EPUB upload when native ISBNs differ from the linked
  Readwise edition, conflict, or cannot be compared. Cancel creates no upload;
  Upload anyway rechecks the file and linked edition before continuing.
- Keep saved-upload recovery, reading-sync links, and session acknowledgments
  unchanged. Use Readwise's current grouping labels in upload guidance.

## Changes in 0.2.23

- Add a manual Upload current EPUB action with background file transfer and
  recovery through saved upload IDs. Existing reading-sync links are preserved.
- Stream EPUB files in the background with verified TLS, bounded memory, and
  separate upload deadlines. The Readwise token is never sent to file storage.
- Check saved uploads before retrying and require confirmation before starting
  a fresh upload. File uploads leave existing reading history intact.

## Changes in 0.2.22

- Release ZIPs now use the lowercase name `readwisebooks-X.Y.Z.zip` and contain
  the `readwisebooks.koplugin` folder. The KOReader menu still says Readwise Books.
- When upgrading from `ReadwiseBooks.koplugin`, close KOReader and move the old
  folder out of `plugins/` before extracting the new ZIP. Keep
  `settings/readwisebooks.lua` and its backup to preserve your sync history.

## Changes in 0.2.21

- Skip unchanged settings saves on suspend and close. Suspend no longer
  requests Wi-Fi, and local sync steps skip live connectivity checks.
- Skip the library download when caught up. Reuse a completed history scan
  while the read-only statistics database is unchanged, and skip overlap
  planning for batches of unchanged, acknowledged rows.
- Poll less often while waiting for Readwise responses. Cancellation,
  timeouts, and safeguards against duplicate uploads still apply.

## Changes in 0.2.20

- Sync reading sessions for finished books while keeping them on Readwise’s
  Finished shelf. Start reread opts into moving a book to Currently reading
  when new reading syncs and reading shelf updates are enabled.
- Keep existing duplicate and overlap checks for session uploads.

## Changes in 0.2.19

- New sessions report KOReader's detected device model when available. Vendor and
  device type are omitted rather than guessed.
- New sessions omit timezone metadata, using the Readwise account's profile
  timezone. Native timestamps are still sent as UTC instants.
- Device attribution is saved with prepared sessions so uncertain uploads can be
  reconciled after a restart or device change. Uncertain uploads from older
  builds retain their original metadata for reconciliation and approved retries.
- Added release metadata, GPL-3.0-or-later licensing, and public setup instructions.

## Changes in 0.2.18

Settings saves now write and verify a sibling temporary file, then atomically
replace the primary file. Failed writes leave the previous primary intact.
Valid backups are preserved; missing-primary recovery keeps the token, mappings,
acknowledgments, and preferences. Sync verifies the primary file directly before
remote writes, rather than accepting a fallback backup as a successful save.

This addresses a reproduced failure path in KOReader's native writer: it can
rename an older primary to `.old` before writing the replacement, then ignore a
write failure. An interrupted or failed save can leave only `.old`. The exact
trigger of the earlier device incident could not be established retrospectively.

Token and page-threshold dialogs now report save failures and preserve the
previous preference. Isolated cache-file tests on the Palma passed normal
saves, aged backups, fallback recovery, and preservation after a failed rename.
File data is synced before publishing; directory sync remains best effort on
filesystems that do not support it. Keep the settings files during upgrades.

## Changes in 0.2.17

**Mark books as finished** controls whether a book marked finished in KOReader
moves to Readwise's **Finished** shelf with its saved completion date on the next
sync. It defaults to on and works with automatic uploads and manual Sync now.
It is separate from **Mark new books as reading**.

With it off, completion dates stay saved locally without holding up session
uploads or leaving a completed run waiting on finished-date updates. Re-enabling
sends eligible saved dates on the next sync. Older completions cannot overwrite
a newer confirmed completion or synced reread. Native reread boundaries and
session duplicate safeguards remain unchanged.

## Changes in 0.2.16

**Mark new books as reading** controls whether newly recorded reading moves a
book to Readwise's **Currently reading** shelf on its next reading upload.
It defaults to on, preserving the previous behavior. It works with automatic
uploads and with Sync now while Automatic uploads is off.

Opening a book alone does not move it. Historical imports do not move shelves.
With this option off, sessions and explicit finished-book updates still upload;
existing shelves and start dates are not reset. Already finished books retain
the Start reread safeguard. Re-enabling applies to later eligible reading uploads
and does not replay already uploaded sessions or retroactively change old books.

## Changes in 0.2.15

Before creating a new book, sync now checks for likely same-author title
variants: `&` versus `and`, punctuation/spacing, and a colon subtitle present
on only one title. Likely matches require a choice in **Resolve books**, even
when there is only one candidate. They are never linked automatically.

Choices show the origin category, shelf, and Readwise ID so you can distinguish
an owned ebook from other copies. A unique valid ISBN still takes priority. An exact title requires a choice
when another plausible same-author copy exists. Saved mappings remain unchanged.

A separate tested maintenance helper, `scripts/migrate_sessions.lua`, supports
journaled session migration between known book IDs. It is excluded from the
plugin ZIP and is not a new automatic sync feature. It verifies copies before
removing originals, and never automatically resends an uncertain copy. Normal
sync still has no session-deletion action.

## Changes in 0.2.14

Readwise Books keeps its original main-menu placement alongside other external
plugins, without the **NEW:** prefix. This replaces the Tools placement in 0.2.13.

## Changes in 0.2.13

Readwise Books appears under **Tools** without KOReader's automatic **NEW:**
prefix, including on fresh installations.

## Changes in 0.2.12

The completed-sync popup and Sync status count only excluded books currently
present in KOReader Reading statistics. Hidden exclusions for removed history
no longer inflate the number. The count refreshes when the popup is built,
without network requests or changes to saved exclusions. If statistics cannot
be read, the popup reports that the count is unavailable.

## Changes in 0.2.11

**Exclude books** refreshes from current KOReader Reading statistics every time
you open the list. Books whose statistics were removed disappear, and new or
renamed entries appear without running sync first. No timer or network request
is needed. Reopen the list after changing statistics.

Saved exclusions and sync bookkeeping remain intact. If a removed book's
statistics return, its saved exclusion applies again. Removing entries from the
file browser's History list alone does not remove their Reading statistics.

## Changes in 0.2.10

Contained native records on the same book, page, and total-page count now count
once using the full containing span. For example, a 4-second record entirely
inside a 15-second record uploads as 15 seconds, not 19. Same-start records are
scanned longest first, including across scan boundaries.

Native statistics, fingerprints, and frozen uploads stay unchanged. The smaller
record is skipped while covered; it is not marked uploaded. Existing confirmed
uploads are not resent. Partial overlaps, different pages/layouts/books, and
uncertain or overlapping remote uploads retain their safeguards.

After upgrading, run **Sync now** to reconsider reading held only for contained
same-page overlaps. Keep `settings/readwisebook.lua`; no reset is needed.

## Changes in 0.2.9

The first upload asks which history to include:

- **Future only (from now)**
- **Last 30 days**
- **Last 365 days**
- **Entire history**

The chosen start date stays fixed; it is not a rolling window. Selecting the
same option again keeps that date. New reading after that date remains eligible.
Existing installations with prior sync activity keep Entire history on upgrade.

Change **Readwise Books → Sync history** later to narrow or widen the range.
Changing it stops the current run; choose Sync now to continue, or automatic
uploads resume when enabled. Older queued work is skipped, not deleted or marked
uploaded. Widening the range makes it eligible again with the usual duplicate
checks. Already uploaded sessions and native statistics are unchanged.

A native reading span is included only when it starts on or after the chosen
date; spans crossing the cutoff are skipped whole. Already prepared sessions use
their saved start date and are never clipped or rebuilt to fit a new cutoff.
Saved finished-date events use their occurrence date. Older completion events
cannot overwrite a newer synced completion or reread when widening the range.

## Changes in 0.2.8

- Session uploads batch up to ten prepared sessions for the same book. Batches
  respect completion/reread boundaries, earlier pending work, and overlap checks.
  Every selected item is durably marked uncertain before HTTP. Per-item results
  are saved before completed native rows are acknowledged.
- One pre-request save now covers the whole batch. Confirmed IDs and source
  acknowledgments each use a batch-wide checkpoint. Already-current reading
  shelves are not patched repeatedly for every session.
- **Exclude books** lists books currently present in Reading statistics. Checked entries are excluded from
  book creation, reading uploads, completion updates, retry prompts, and holds.
  Check **KOReader Quickstart Guide** to skip the manual. Open a book to discover
  with statistics enabled if it is not yet listed.

Changing exclusions stops the current run. With Automatic uploads off, choose
Sync now to continue with other books. Exclusions persist across restarts; native
history, saved acknowledgments, queued work, and existing Readwise records stay
intact. Uncheck a book to make its pending history eligible again; uncertain
uploads still require reconciliation or explicit retry approval.

A host fixture with 25 separate sessions dropped from 25 POST requests and 102
full-state saves to 3 POSTs and 11 saves. This measures work avoided, not Palma
timing; the initial import still needs KOReader awake and online.

## Changes in 0.2.7

- **Retry failed items** asks before retrying uncertain reading sessions. After
  confirmation, it fetches the full current session list and resends each selected
  missing session at most once. Matches are acknowledged; overlaps, ambiguous
  matches, and failed lookups stay held. Ordinary Sync now never grants retries.
- Exact duplicate statistics with the same book identity, page, start, duration,
  and total pages count once, including duplicates across scan boundaries.
- Page-zero rows keep their reading time at zero progress. Negative pages,
  invalid totals, and genuine overlapping spans remain held.

No native statistics are changed, and no settings reset is needed. Retrying an
uncertain write cannot be guaranteed duplicate-free: an earlier upload could
appear after the check. Permission expires with this run; another lost response
requires another explicit confirmation. Uncertain book creation is still only
reconciled, never recreated automatically.

## Changes in 0.2.6

Going back to earlier pages starts a separate reconstructed session instead of
holding that reading. All recorded reading time is retained, and positions within
each uploaded session remain non-decreasing. Reading previously held only for
backward navigation is reconsidered by Sync now; no settings reset is needed.
Already uploaded reading stays acknowledged. Other holds still apply.

## Changes in 0.2.5

- **Automatic uploads** controls the existing automatic triggers. With it off,
  **Sync now** runs once without changing the switch. Native reading and finished
  dates continue to be saved locally.
- Each manual run reports its result: done with nothing uploading, finished with
  books on hold, or stopped with an error. It leaves no automatic retry scheduled.
- **Sync status** says whether work is running, scheduled, or idle, and whether
  automatic uploads are on. Held items do not mean an upload is still running.
- During a run or while waiting for Wi-Fi, the action becomes **Stop current
  sync**. Stopping also cancels pending requests to sync after connecting.

There is no new schedule or timer. Android still needs KOReader open and awake.

## Changes in 0.2.4

Sync and connection-test HTTP requests run in a KOReader subprocess, with one
request at a time. Page turns and menus can continue while the network waits.
Sync bookkeeping stays in the main process. Pausing, suspending, disconnecting,
or replacing the token cancels an in-flight request; interrupted uploads remain
uncertain and are reconciled before any retry. A worker deadline also bounds DNS
and other network stalls. There is no fallback to blocking HTTP on the UI thread.
History scans and durable saves still run in the main process and may cost time.

On the Palma, choose Sync now and turn pages or open menus while it works. Try
sleep/wake and pause/resume during syncing, then check that uploads resume without
duplicates. Keep `settings/readwisebook.lua`; this upgrade needs no state reset.

## Changes in 0.2.3

Checking already-uploaded history no longer rewrites and reloads the full sync
state for every batch. New uploads still save their recovery information before
any remote write. Pause Readwise sync to compare reading responsiveness; pending
work is preserved.

## Changes in 0.2.2

Sync status now uses plain language:

- **Working:** a check/upload is running or waiting to start. Keep KOReader open
  and online, or follow the displayed action if reading is waiting for book close.
- **Caught up:** a complete check finished, with no pending uploads, finished-date
  updates, or held books. The popup says Done and shows the last check time.
- **Needs attention:** a check stopped or some books remain held. When scanning
  finished, it explicitly says Finished checking; the remaining books are listed.
- **Idle:** no uploads are running. Choose Sync now to check pending reading.

Held books are grouped by title, including separate reasons when more than one
thing blocks a book. The list scrolls when long. There are no raw-record counters,
partial queue totals, or API terminology. Reopen the popup to refresh its snapshot.
A restart or new reading requires another check before Caught up can appear.
Opening status does not upload, discard, or force-retry anything.

## Changes in 0.2.1

- Document digests anchor upload identity across title/author corrections. Existing
  0.2.0 keys remain aliases so mappings, acknowledgments, and manifests stay valid.
- Native close invalidates the active scan before completion is released. Earlier
  late-flushed rows upload first, including rows behind the previous cursor.
- A single page finalized by native close can mark new reading without an extra
  page turn. Native short visits and paused recording do not fabricate reading.

Keep `settings/readwisebook.lua` during upgrade; no reset or token re-entry is needed.
