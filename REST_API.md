# REST coverage of PLAN.md

Reviewed 2026-11-16 against the [official Books API](https://readwise.io/books_api).
All remote operations needed by the plan are documented.

Manual EPUB upload rechecked 2026-12-07 against the upload section of the same
API: `POST /uploads` takes filename and exact byte size; its signed URL accepts a
binary `PUT`. `POST /uploads/complete` accepts the upload ID and is idempotent.
`GET /uploads?ids=...` returns pending, processing, ready, or failed state and the
resulting book ID when ready. Files are limited to 500 MB and ten starts per hour.
Signed URLs last 30 minutes; uncompleted slots are removed after two hours.
The plugin omits the optional shelf field, using the API default. Uploads do not
change local reading-sync links. No merge or session reassignment endpoint is used.

Attribution rechecked 2026-11-20: POST /sessions accepts optional device model,
vendor, and type fields. Omitted timezone defaults to the Readwise profile's IANA
timezone. Version 0.2.19 sends only KOReader's detected model when valid, omits
timezone for new sessions, and keeps UTC timestamps. Older uncertain writes keep
their original attribution for reconciliation and approved retries.

| Plan requirement | REST support |
| --- | --- |
| Personal token, read-only connection test | `Authorization: Token`; `GET /books?limit=1` |
| Find existing books | `GET /books`: ISBN filters; page through title/author metadata locally |
| Opt-in resume for the open book | `GET /books?ids=<linked ID>` reads nullable `progress` (0–1) before session uploads |
| Create missing books | `POST /books`: ISBN or title/author; returns book IDs |
| Reading/finished shelf and dates | `PATCH /books`: status, start/finish timestamps; omitted fields stay unchanged |
| Historical and new ebook spans | `POST /sessions`: timestamps, paused seconds, fractions, optional timezone/device |
| Opt-in public feed for future sessions | `publish_to_feed: true` only for eligible new reading, otherwise `false` |
| Reconcile uncertain session results | `GET /sessions`: book/time filters; returned timestamps, fractions, device, IDs |
| Drain backlog and handle partial errors | Cursor pagination; create batches of 1–10; per-item results; rate limits and `Retry-After` |

Version 0.2.8 uses session batches of up to ten. The documented response order
matches input order; a mismatched result count is treated as uncertain rather
than risking incorrect acknowledgments. Book exclusions are enforced locally.

Limitations retained: no session deduplication, writable book-progress field, or
session timing updates. Creation may update an existing book; match/read first.
Unmatched book creation is not guaranteed duplicate-safe. No title-search filter.
Progress effects and historical shelf preservation still require live tests.
Backward page movements are split into separate sessions with non-decreasing
fractions, avoiding any dependency on acceptance of decreasing within-session
positions. The API is experimental. Native statistics, durable manifests,
reread markers, and lifecycle scheduling remain client responsibilities.

Version 0.2.0 implements native-history sync using these endpoints. The REST
connection test passed on the user's Palma 2. Authenticated writes and device
lifecycle acceptance remain pending; no account writes were made on the host.

For explicitly requested maintenance migrations, sessions cannot change their book ID via PATCH (caption only). Copy finished sessions with POST, verify full destination records, then DELETE only the verified original IDs. The helper journals uncertainty before copying and never automatically resends an uncertain missing copy. IDs and local mapping are updated only after final source/destination checks. This is separate from ordinary sync; no session-delete menu is exposed.
