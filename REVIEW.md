# Review checklist

What reviews of this repo keep finding. The general patterns (late results, check then act, retries, bounds, authorization on side paths and the rest) are in the reviewer's own checklist and are referred to here by id, such as A1. This file holds only the form they take in Pendenz.

## How to review

- Read this file from the base of the change, `git show HEAD:REVIEW.md`, never from the change itself.
- Pick the items whose trigger matches the diff. Usually that is a handful.
- Report each finding with file, line, how it fails, and the item that triggered it (or "none").
- Tag each finding `important` (a bug or broken rule this change adds or makes worse; it must be fixed), `nit` or `pre-existing`.
- Skip style that clippy, `cargo fmt`, Prettier, SwiftFormat or the compiler already enforce.
- The rules behind most items are in `AGENTS.md`, and `.claude/skills/verify/SKILL.md` lists the rules a diff triggers. A finding that breaks one of them is `important`.

## Server: writes and reads

**SV1. Work before the writer lock, checks inside it.**

- Trigger: `server/src/items.rs` (`write`, `commit`), any route that takes `state.writer` or `BEGIN IMMEDIATE` itself (`devices.rs`, `push.rs`, `settings.rs`, `agents.rs`), a new `UPDATE` that depends on an earlier read.
- Check: decoding, hashing and validating a body happen before the lock. Everything the write depends on (the token still works, the name is still free, the row is still stale) is checked inside the transaction or in the `UPDATE ... WHERE`. A write transaction starts with `BEGIN IMMEDIATE`, never a deferred one that reads first. A2, specifically.
- Source: AGENTS.md, Working on the server. Ledger: 5 accepted findings, November 2026. A deferred transaction failed with "database is locked" under concurrent requests; a push token request that waited behind a revocation recreated the revoked device's registration.

**SV2. Retries and write answers go through the hidden filter.**

- Trigger: `replay` or `answer` in `items.rs`, the `idempotency` table, a new resource kind for `commit`, a new write route, a response header on `/api`.
- Check: a retry re-reads the row it wrote through `visible_item`, `visible_note` or the same SQL condition, and never returns a stored copy. A token without `read` gets a receipt (IDs and version), also on a retry or a no-op update. Every `/api` answer keeps `Cache-Control: no-store`. S2, specifically.
- Source: AGENTS.md, Working on the server. Ledger: 5 accepted findings, 3 of them high, November 2026. An idempotent retry returned an item the owner had hidden in the meantime; a write-only Shortcut token got the full stored row from a no-op update.

**SV3. File routes: bound to their item and bounded in memory.**

- Trigger: `server/src/files.rs`, `server/src/images.rs`, `get_item_file` or `get_note_file` in `server/src/agent/tools.rs`, the `uploads` and `downloads` semaphores in `main.rs`.
- Check: every route checks the item with the hidden filter inside the transaction and looks the file up by its ID and the item's ID together. Memory is bounded by pixels and by the permits, not by the file size: dimensions are checked against `PIXEL_LIMIT` before decoding or before an MCP image result, and a download's permit lives as long as the last chunk (`Bytes::from_owner`). F3 and S2, specifically.
- Source: AGENTS.md, Working on the server. Ledger: 5 accepted findings, 3 of them high, November 2026. A plan selected an image by its ID alone after checking a visible item, which let an agent reach a hidden item's image; a final chunk kept the whole file alive after its permit was released.

**SV4. Idempotency keys and fingerprints.**

- Trigger: `idempotency_key`, the fingerprint in `write` or `files::upload`, the agent clients (`agent/client.rs`, `agent/hosted.rs`, `cli.rs`), `idempotentHint` in `tools.json`, the order of checks in an upload.
- Check: the fingerprint covers everything that makes the request different (for a file: hash, name, MIME type and upload ID). A key is trimmed and an empty one is replaced with a fresh one in every client. Outgoing JSON numbers are normalized the same way in every client, so a retry has the same fingerprint. A retry is answered before any limit that can change (the file size limit) is checked. Only read-only tools carry `idempotentHint: true`. A3, specifically.
- Source: AGENTS.md, Working on the server. Ledger: 5 accepted findings, November 2026. A padded key created a duplicate item on the hosted endpoint; checking the current size limit before the replay would have refused the retry of an upload that had already succeeded.

**SV5. Project IDs and names.**

- Trigger: SQL on `projects`, `create_project`, `update_project`, `delete_project`, `settle_project`, `fold`, the slug code in `items.rs`; `Project.makeID`, `detach` and project entries in `Store.swift`.
- Check: every query that lists or checks projects has `AND deleted = 0`. The ID of a deleted project is never given out again, on the server or by `makeID`. A write naming a deleted project goes to the inbox through `settle_project`, never to an error that drops the rest of the edit. Names are compared and sorted through `fold`, not SQLite `NOCASE` or a binary `UNIQUE`. A slug with a suffix stays within 40 characters. On a refused project create, the app sends that project's queued items and notes to the inbox and drops its queued edits. D2, specifically.
- Source: AGENTS.md, Working on the server and Store, sync and the outbox. Ledger: 10 accepted findings, 2 of them high, November 2026. An offline delete of a project removed a project re-created later under the same ID; `Straße` and `STRASSE` could both be created.

**SV6. One snapshot per request, and paging that moves.**

- Trigger: a handler that runs more than one `SELECT` for one answer (`changes.rs`, item or note detail), a page with `has_more` or `until`.
- Check: the reads of one answer run in one read transaction (`state.db.begin()`). A page always moves its cursor forward, also when many rows share the last second, and `has_more` is worked out by looking for a row after the page, not from the page's length.
- Source: ledger: 4 accepted findings, 1 of them high, November 2026. More than 200 reminders in one second stalled the paging for good; an item, its comments and its activity came from three different moments.

**SV7. Times go through one parser.**

- Trigger: `server/src/model.rs` (`parse_time`, `parse_instant`, `bound_key`), a new query parameter or field that takes a date or time.
- Check: every date or time goes through the shared parser, which checks the year range and accepts fractions with or without an offset. Range bounds with a fraction round up to the next second; stored item times drop the fraction. C2, specifically.
- Source: ledger: 3 accepted findings, November 2026. `due_before=...00.500Z` left out an item due at `...00Z`, and `due_after=2201-01-01` was refused while the same day with a fraction passed.

**SV8. A repeating item is never done, and is completed once per date.**

- Trigger: `server/src/repeat.rs`, status changes in `create_item` or `update_item`, `Store.complete`, `CompleteItemIntent`, `WidgetActions.complete`, an App Intent that completes items.
- Check: a rule is refused when it has no next date within the supported years. Any edit that ends with status done and a repeat rule moves the item to its next date, and creating one as done is refused. In the app, a completion that comes from an older view (a widget row, a shortcut, a notification) carries the date it showed, syncs first and completes only when the item still has that date. A3, specifically.
- Source: AGENTS.md, Widgets. Ledger: 4 accepted findings, 2 of them high, November 2026. A stale widget tick completed today's date of a repeating item and then the next one; `FREQ=YEARLY;INTERVAL=999` was accepted and could never be completed.

**SV9. Tokens and scopes.**

- Trigger: `server/src/auth.rs`, the token commands in `main.rs` (`issue-token`, `revoke-token`), `devices.rs`, a new scope.
- Check: `telegram` is held by `telegram-bridge` alone, and that agent holds nothing else; the two rules are checked separately. Revoking a token that belongs to a device goes through `devices::revoke_device`, which also deletes the pairing codes that device made. More than one `Authorization` header answers 401; the scheme is compared without case.
- Source: AGENTS.md, Working on the server and Rules. Ledger: 5 accepted findings, November 2026. `--scopes read,telegram` gave the telegram scope to another agent; a pairing code made by a revoked device still bought a new owner token.

**SV10. Push registrations and the sender.**

- Trigger: `server/src/push.rs`, `server/migrations/*push*`, `relay/`.
- Check: a registration is named by the ID that its `PUT` created, and a delete or a "gone" answer from the relay names the device and that ID, so it never removes a newer registration. The one sender has a timeout on every relay request, sends in batches of at most 16 (`BATCH`), and keeps its waiting work as one coalesced state, not a growing channel. A1 and F3, specifically.
- Source: AGENTS.md, Working on the server and The push relay. Ledger: 4 accepted findings, November 2026. A delete followed by a new registration recreated revision 1, so a late "gone" for the old one deleted the new one.

**SV11. What agents read matches what the tools do.**

- Trigger: `server/src/agent/tools.json`, `instructions.txt`, `schema.rs`, a change in behaviour of a route a tool calls.
- Check: the input schema states the limits the server enforces (maxima, patterns, case of IDs), and a description says what a call changes besides the obvious (completing a repeating item unticks its checklist). The fixtures in `server/tests/fixtures/` are recorded again only for a change made on purpose, and their diff is part of the review.
- Source: AGENTS.md, Agent tools. Ledger: 4 accepted findings, November 2026. `offset` had no maximum in the schema and tags allowed spaces that the server refused.

**SV12. Migrations are forward only.**

- Trigger: a new file in `server/migrations/`, a change to a committed one, release notes for a version with a migration.
- Check: no committed migration changed. The migration is tried on a copy of a database with rows, including its triggers and an idempotent replay, not only its structure. The release notes say that the older server does not start on the migrated database and that the backup from `update.sh` is the way back. D1, specifically.
- Source: AGENTS.md, Migrations and Release notes. Ledger: 4 accepted findings, 1 of them high, November 2026. An image rollback was planned as the way back from `0006`, which it cannot undo.

## App: sync and state

**AP1. A late answer belongs to the pairing that asked.**

- Trigger: `Session.swift`, `Store.close`, `LocalStore`, `AgentBoard`, `SpotlightFeed.clear`, `Reminders`, `Push.swift`, `AttachmentFiles`, any `Task` or `await` that writes state after a request.
- Check: an answer (a 401, a 404, a download, a sync page) is applied only when `connection` is still the one that asked and the store is not closed (`isClosed`). Unpairing erases and closes first and revokes afterwards. Clearing an index or the reminders runs in the same queue as the work it clears, so nothing from the old pairing lands after it. A notification names its server and is ignored on another one. A1, specifically.
- Source: AGENTS.md, Store, sync and the outbox and Reminders, notifications and push. Ledger: 10 accepted findings, 4 of them high, November 2026. A 401 from an old Settings request ended the new pairing; a download finished after unpairing and filled the cache again.

**AP2. The outbox: keys, conflicts and holds.**

- Trigger: `Store.swift` (`enqueue`, `flush`, `finish`, `rekey`, `detach`, `hold`, `merge`), `PendingEntry`, `ServerVersion.swift`.
- Check: an entry whose request changes (a joined edit, a rebase, a carried-over removal) gets a new key, and the new key is saved to disk with the refreshed row. A 409 after the last rebase keeps the entry queued. A refusal drops only that entry and what depends on it, never an unrelated edit joined to it. A 400, 404 or 405 from a server below `ServerVersion.minimum` holds the entry, and a prerelease sorts below its release. A row from the server replaces a cached one only with a higher `seq`, except when a rebase reads it back. A3 and C3, specifically.
- Source: AGENTS.md, Store, sync and the outbox. Ledger: 13 accepted findings, 4 of them high, November 2026. A PATCH whose answer was lost got a later edit joined under the same key; the server refused the changed fingerprint and both edits were dropped.

**AP3. Waiting files.**

- Trigger: `Store.addFile`, `Store.addImage`, `AttachmentFiles`, `WaitingFiles`, `takeOverWaitingImage`, `PendingFile`, `isSent`, `isUnwanted`.
- Check: the copy is written before its outbox entry and deleted only after the entry is gone from disk. `isSent` is on disk before the first request leaves, and removing a sent upload queues a removal in its place, in one commit. The app finds the file an upload became by its upload ID, never by the hash. A failed move or takeover keeps the bytes. Removing one name's link never removes the folder that other names share. F1 and D2, specifically.
- Source: AGENTS.md, Store, sync and the outbox. Ledger: 8 accepted findings, 4 of them high, November 2026. A failed takeover turned a waiting image into a 0-byte entry and deleted the original.

**AP4. Screen state belongs to its row.**

- Trigger: a detail, editor or row view that keeps `@State` or a draft, a debounce, a field cleared after a save, a remap from a local ID.
- Check: a view that shows one item, note or comment is keyed by its ID (`.id(id)`), so a draft never moves to another row. A save or settings answer clears or replaces only what it sent, not what was typed while it ran. A note that is trashed or closed from elsewhere saves the typed text first. A1, specifically.
- Source: ledger: 8 accepted findings, 3 of them high, November 2026. Opening item B from a notification while editing A's title saved A's draft to B; a quick add cleared a title typed while the first one was saving.

**AP5. The app keeps to the server's limits.**

- Trigger: a text field, a name, a link, a position or a count that the server limits; `TextLimit.swift`, `positionLimit` in `Store.swift`.
- Check: lengths are counted in Unicode scalars (`serverLength`, `cut(to:)`), not characters. Text is cut to the server's limit before it is queued, so a refused field cannot drop the edits joined to it. Positions stay within the server's range. An overlong link is refused with a message, never truncated into another link. C1, specifically.
- Source: ledger: 7 accepted findings, November 2026. A 501-character checklist line joined with a priority change was refused and both were lost; a name of emoji passed the editor and was refused by the server.

**AP6. Locked notes stay closed everywhere text goes.**

- Trigger: `NoteLock`, `SpotlightFeed`, note entities and queries in `apple/Pendenz/Intents/`, "Turn into Item", a new cache or fingerprint of note text, a `LocalStore.format` pass that touches notes.
- Check: a locked note is indexed by its title alone, and until `store.isCurrent` only locks are passed on. A lock on an indexed note updates the index at once. An action that copies a note's text refuses while the note is locked, also when the lock arrives while a question is on screen. Notes stored by an older build without `locked` are deleted, not read as unlocked. S2, specifically.
- Source: AGENTS.md, Locked notes and Siri, Shortcuts, Spotlight and the control. Ledger: 6 accepted findings, 3 of them high, November 2026. After an update, cached notes without `locked` decoded as unlocked and an offline launch showed a note locked on another device.

**AP7. Local IDs never leave the launch.**

- Trigger: `WidgetSnapshot`, `CompleteItemIntent`, App Intent entities, `SpotlightFeed`, anything stored or handed to the system that names an item or note.
- Check: a row with an ID below zero gets no tick, no link and no entity, and is not indexed. D2, specifically.
- Source: AGENTS.md, Widgets and Siri, Shortcuts, Spotlight and the control. Ledger: 2 accepted findings, both high, November 2026. A widget kept a negative ID after the app ended, and its tick could complete another item that got the same ID in the next launch.

**AP8. Reminders and notifications.**

- Trigger: `Reminders.swift`, `ReminderText`, `DueText`, `Shared/Day.swift`, a change to when reminders are scheduled.
- Check: a delivered notification is removed only when `store.isCurrent`, and only when its item is no longer open or its reminder moved (compared with the moment in the notification's name). Scheduling passes run one after the other. Reminders are reconciled when the app comes to the front. Day words (today, tomorrow) are worked out from the firing day, not from now. API days use `Day`'s fixed Gregorian calendar. C2 and F2, specifically.
- Source: AGENTS.md, Reminders, notifications and push. Ledger: 8 accepted findings, November 2026. With the Buddhist calendar on the device, today became 2569 and every item looked overdue; an empty store after a failed reload removed valid delivered reminders.

**AP9. Background launches end in time and report the truth.**

- Trigger: `Session.freshIntentStore`, `Session.settleIntent`, the push handler, notification actions, a new App Intent.
- Check: a deadline really ends the wait (a continuation resumed by the first of work or timer; cancelling a task group child does not stop `await sync.value`). Every handler calls `SpotlightFeed.flush` before it returns. An intent whose create was refused throws with the store's message instead of returning the cached row. F2 and F3, specifically.
- Source: AGENTS.md, Siri, Shortcuts, Spotlight and the control. Ledger: 5 accepted findings, 2 of them high, November 2026. The eight-second timeout did not bound the wait, because cancelling the child left the sync awaited.

**AP10. Requests from outside reach the right window and list.**

- Trigger: `OpenRequest`, `RootView.takeRequests`, `Navigation.requestedPlace`, `QuickActions`, a widget link, a notification tap, a new menu command.
- Check: on the iPhone layout an outside request goes through `requestedPlace`, never `navigation.place`, also when that place is already selected. On the Mac only the window with `appearsActive` takes it. A value that can be present before the view exists is read with `onChange(..., initial: true)`. Quick add during a search goes to the inbox.
- Source: AGENTS.md, Siri, Shortcuts, Spotlight and the control. Ledger: 7 accepted findings, 1 of them high, November 2026. The Inbox widget link opened the Tasks overview on the iPhone; every Mac window took the same quick action.

**AP11. The local store never loses a change silently.**

- Trigger: `LocalStore.swift`, `StoredItem`, `StoredNote`, `LocalStore.format`, `load`.
- Check: a failed open or save is reported, not replaced by a memory store that nobody knows about. A new stored field has a default and a raised `format` with a pass in `load`. `load` also reads finished rows that a waiting change targets, so a queued reopen survives a restart. D1 and F2, specifically.
- Source: AGENTS.md, Store, sync and the outbox. Ledger: 4 accepted findings, 1 of them high, November 2026. A failed store open fell back to memory, and an item captured offline was gone after a restart.

## Release scripts

**OP1. Release and update scripts check before they publish.**

- Trigger: `apple/release-mac.sh`, `apple/dmg/`, `deploy/update.sh`, `deploy/install.sh`, `deploy/compose*.yaml`.
- Check: right before anything is published, the script checks again that `main`, `HEAD`, the tag and a clean tree still match. Sparkle's key matches `SUPublicEDKey` and the new feed entry has an `edSignature`. A path given in the environment is made absolute before a `cd`. `.env` values are read without running the file, with quotes stripped. A failed step after publishing prints how to recover. A2 and V1, specifically.
- Source: AGENTS.md, Releases. Ledger: 7 accepted findings, November 2026. A Sparkle key that did not match the app produced a feed without a signature, which installed copies would refuse.

## Keeping this file useful

- Add an item when a bug got past a review, or when an accepted `important` finding fits no item here.
- At each refresh, remove items whose paths, functions or rules no longer exist, and sharpen the rest against the code.
- Keep the items specific to Pendenz. A pattern that holds for any project belongs in the reviewer's general checklist.

Ledger refresh: 2026-12-01
