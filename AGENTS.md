# Pendenz

Tasks, reminders and notes for one person, with a server that agents can work from and a native app for iPhone, iPad and Mac. This is the working guide for the repo, for people and coding agents alike.

## Read first

- `README.md` for what Pendenz is and how to run it.
- `docs/design.md` for how it works and why. Its section on what was left out on purpose lists protections a single-person server does without. Do not add those back without a discussion first.
- `docs/self-hosting.md` for deployment, tokens, backups and the clients.
- `CONTRIBUTING.md` for how changes are proposed and reviewed.
- `.claude/skills/verify/SKILL.md` for the checks to run before a commit and a pull request, and how to report them.
- Reviews follow `REVIEW.md`; read it from the base of the change.

## Stack

- Server: Rust 1.100 (edition 2024, pinned in `rust-toolchain.toml`), Axum, SQLite through sqlx, in `server/`.
- MCP server and agent CLI: Rust, in the same binary, in `server/src/agent/`.
- Tooling: Node 24 and pnpm 12 for Prettier, the push relay and the icon scripts.
- Apps: `apple/Pendenz.xcodeproj`, one SwiftUI target for iPhone, iPad and native Mac with a widget extension and, for iPhone and iPad, a share extension inside it, Xcode 27, Swift 6 with the main actor as the default. Check Liquid Glass and other new API names against the current SDK before using them.
- Push relay: a Cloudflare Worker in plain JavaScript, in `relay/`.
- Hosting: two containers with Docker Compose, in `deploy/`.

## Working on the server

- Run it locally with `pnpm dev:api` (loopback only; a request without a token acts as the owner). `pnpm check` runs clippy and the format checks and `pnpm test` the tests, and CI runs the same on every push.
- A server belongs to one person, the owner, whose actor ID is `owner` (`auth::OWNER`; the first migration called it `leo`, and `0006` renamed it). Use the constant in code, and write "the owner" in texts for people and agents, never a name. `pendenz set-owner-name` sets the name that `workspace.actors` shows.
- Every write to an item, comment, project or note goes through `write` in `server/src/items.rs`: one writer, one `BEGIN IMMEDIATE` transaction, an idempotency key. Every read or write of an item or note goes through the hidden filter (`visible_item`, `visible_note` or the same SQL condition). Keep both when adding routes.
- The device routes in `server/src/devices.rs` are the exception: they take the writer lock and `BEGIN IMMEDIATE` themselves and use no idempotency key. `POST /api/pair` is the only API route without a token; it is added to the router after the auth layer on purpose. The device routes need a human token with the approve scope (`require_owner`), except a pairing code with scopes (`{"scopes": [...]}`), which any owner token may make for scopes it holds itself; it never makes a code for more. A code without scopes needs every device scope. A code pairs only while the token that made it works.
- A token without the `read` scope gets a receipt from a write, never the stored row.
- The push token routes in `server/src/push.rs` are device routes too: `PUT` and `DELETE /api/push-token` take the writer lock themselves, use no idempotency key and need a paired device. The one sender task there is woken by `write` after its commit (`state.push.changed`). Any other code that changes what the apps sync has to wake it as well. Without `PENDENZ_PUSH_RELAY` the server sends nothing; to see a push locally, start a stand-in for the relay that answers `{"results": [{"status": "sent"}]}` per device.
- The file routes are in `server/src/files.rs`, for items and for notes (`Holder`). Pictures are files too, with a `width` and `height` the server reads on upload. Each route checks the item or note with the hidden filter and looks the file up by its ID and the holder's ID together; a file must never be read or deleted by its ID alone, or an agent reaches the file of a hidden item or note through one it may see. `items.files` and `notes.files` are the only copy of the metadata and no PATCH can write them. The upload is the raw body, read and hashed in `files::upload` before the writer lock and handed to `items::commit`. A retry is answered before the size limit is checked; keep that order, or a lowered limit refuses a file the server already holds.
- `server/src/images.rs` keeps the image routes of 0.2.0 for apps of that release, and `Attachments` in `model.rs` writes the old `images` list for them. Both reach only the pictures among the files and go together once no 0.2.0 app is left. Add nothing to them.
- `PATCH /api/settings` (`server/src/settings.rs`) is for the owner's devices only (`require_owner`), like the device routes: it takes the writer lock itself and needs no idempotency key. Every changes page carries the settings.
- `locked` on a note is not an access rule: `visible_note` and the hidden filter do not look at it, and they should not start to. Anyone may set it, only the owner's tokens may clear it (`guard_unlock` in `server/src/notes.rs`).
- A note is appended to with `{"append": "text"}` on its PATCH route, which takes no version. Use it wherever an agent adds to a note: a PATCH with a whole body and a version can overwrite what the owner typed in between.
- A deleted project keeps its row with `deleted` set. Add `AND deleted = 0` to every SQL query that lists or checks projects. `DELETE /api/projects/<id>` moves its items and notes to the inbox in the same transaction, and `settle_project` sends a later write that still names it to the inbox too. The ID of a deleted project is never given to a new one.
- Queries that should use the partial indexes for open items have to repeat `status <> 'done' AND trashed = 0 AND archived = 0` as SQL literals.
- The telegram scope belongs to the agent ID `telegram-bridge` alone, which gets no other scope.
- Status reports are in `server/src/agents.rs` and `server/src/report/`. `PUT /api/agents/me/report` needs the `report` scope and an agent; it takes the writer lock itself, writes no activity row, no changes and no push, because it runs every two minutes. `GET /api/agents` is for human tokens only: agents never read reports. The report types in `report/mod.rs` are the schema; a new field gets a default and a bound in `Report::bounded`, and the app's `AgentReport` reads it as optional. `POST /api/agent-codes/redeem` is the second route without a token, added after the auth layer next to `/api/pair`.
- The scheduled report job updates its own binary to the server's version (`report/update.rs`, `--update`, which `report install` writes unless `--no-update`). Keep the order: the report first, then the update, so an update can never cost a report; never past the server's version, never a pre-release, never down.
- `pendenz report --profile <name>` is a second agent on the same machine (`report/setup.rs`): its own connection file, job, log and state folder, and `send_report` uses only that connection. A Hermes profile (`~/.hermes/profiles/<name>`) has no gateway state of its own; `hermes.rs` reads the root's and keeps each profile's platforms (`<name>:<platform>`) with that profile.
- The energy sampler (`report/energy.rs`, `pendenz report energy`) is the one long-running part of the collector, and `report/smc.rs` the one place with `unsafe` code: IOKit calls to the Mac's System Management Controller, with the C layout checked at compile time. Keep the sampler the only writer of `energy.json` (it holds `energy.lock`), count an interval only when the monotonic and the wall clock agree it was short, and leave the report command reading the file, never the SMC. `report install --energy` installs it, and later installs keep it in step with the report job.
- The collector sources in `server/src/report/` read other programs' files (`~/.hermes`, `~/.claude`). Each may be missing or change shape: a source that fails leaves its part out of the report, never the whole report. Nothing from a prompt, a message or a chat goes into a report. A job's `skill_summary` comes from the frontmatter `description` of a skill the job names (`report/skills.rs`), never from its prompt or the skill's body. A failed job sends the first line of its error, with the home folder shortened and key-like words removed (`report/text.rs`), because the owner needs to see why it failed; only the owner's devices read it.

## Releases

- CI builds the server image for `linux/amd64` and `linux/arm64` with Docker's reusable workflow (`docker/github-builder`, `.github/workflows/build.yml`), for every push to `main` and every tag `v*`. `update.sh` checks the labels `org.opencontainers.image.source` and `org.opencontainers.image.revision` that it sets; keep `set-meta-labels`.
- To release, raise `version` in `server/Cargo.toml` on `main`, then tag that commit `v<version>` and push the tag. CI refuses a tag that does not match the version, publishes the tags `<version>`, `<major>.<minor>` and `latest`, and creates the GitHub release. A version with a hyphen (`1.3.0-rc.1`) becomes a pre-release and moves neither `latest` nor `<major>.<minor>`.
- The server and the Mac app share one version and one release. After CI has made the release `v<version>` for a pushed tag, `apple/release-mac.sh <notes.md>` adds the Mac app to it, on the Mac that holds the Developer ID certificate and the Sparkle key, never in CI. It runs on `main` at the tagged commit and takes the version from `server/Cargo.toml`: it archives with `developerid`, checks that the Sparkle key matches the app, exports with Developer ID, checks the signature, push in production and the version, makes the DMG, notarizes and staples it, checks that the feed entry is signed and that `main` has not moved, waits for CI's release, attaches the DMG, adds the notes under "Mac app", and then commits the Sparkle feed `apple/appcast.xml` to `main`. A pre-release gets no Mac build. The build number is the number of commits on `main`, because Sparkle compares it. The script reads the team and the App Store Connect API key from the environment (see its header); keep both out of the repo. The API key cannot make Developer ID provisioning profiles, so the export signs by hand with two profiles made in the developer portal (Profiles, Developer ID, Mac), one for the app and one for the widget extension, and they are renewed with the certificate.
- On a build machine, where nobody is there to answer the Keychain, set `SPARKLE_KEY_FILE` to the Sparkle key exported with `generate_keys -x`: the Keychain asks before an unsigned tool such as `generate_keys` may read the key. The Developer ID identity has to be in a keychain that is unlocked in the session that runs the script, and a session started over SSH, or a tmux server started from one, cannot use the Keychain at all. Run the script from the desktop session, for example through a LaunchAgent.
- `apple/dmg/make-dmg.sh` makes the DMG: a window with the app, an arrow and the Applications folder on a light ground (`apple/dmg/background.swift` draws it at release time). Finder lays the window out, so the script opens a Finder window of its own for a few seconds. Where Finder prefers tabs, `open` would add a tab to another window, which is why it uses `make new Finder window`.
- The Sparkle key is the Keychain account `pendenz` (`generate_keys --account pendenz`), and its public half is `SUPublicEDKey` in `Config/Info.plist`. Without the private key no update can reach the copies already installed, so keep a copy outside the Keychain.
- Neither workflow runs for a push that changes `apple/appcast.xml` alone.

### Making a release

Ask the owner before the tag: a pushed tag publishes the release and the image, and servers on the nightly timer take `latest` that night.

1. Merge every pull request that goes in. Then run `apple/uitest.sh` once on the merged `main`: each pull request ran the tests alone, and the seeds and tests of two can get in each other's way. Wait until CI on `main` has passed.
2. Raise `version` in `server/Cargo.toml` and record the agent fixtures again (`PENDENZ_RECORD_FIXTURES=1 cargo test --test agent`), since they hold the version. When the apps start to send something new, `ServerVersion.minimum` goes up in the same change.
3. Tag the commit (`git tag -a v<version> -m "Pendenz <version>"`), push the tag and wait for CI. It writes a release with the image line and a list of the merged pull requests.
4. Add the sections `## Server` and `## iPhone and iPad` to that release between the image line and "What's Changed" (`gh release edit v<version> --notes-file <file>`).
5. Update the owner's server with `update.sh <version>`, which takes a backup first. Then check that it answers with the new `Pendenz-Version`, that `/readyz` answers 200 and that a request without a token gets 401.
6. Run `apple/release-mac.sh <notes.md>` on `main` at the tagged commit, with the team and the API key in the environment. It adds `## Mac app` with the notes to the same release and puts the same text in the update window of Sparkle. It does not ask before it publishes. Do not switch branches in that checkout while it runs, because it builds from the working tree.
7. Install the new build on the owner's iPhone when it is paired with this Mac and reachable. Until the App Store, this is how the phone gets an update:

   ```sh
   xcodebuild -project apple/Pendenz.xcodeproj -scheme Pendenz -configuration Release \
       -destination 'id=<device>' -derivedDataPath <dir> \
       -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
       -authenticationKeyPath <key.p8> -authenticationKeyID <key id> -authenticationKeyIssuerID <issuer> \
       DEVELOPMENT_TEAM=<team> MARKETING_VERSION=<version> CURRENT_PROJECT_VERSION=$(git rev-list --count HEAD) build
   xcrun devicectl device install app --device <device> <dir>/Build/Products/Release-iphoneos/Pendenz.app
   ```

   `xcrun devicectl list devices` names the device. Without `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` the build calls itself 0.1.0 (1). A locked phone takes the install, but the app cannot be launched until it is unlocked.

### Release notes

The notes are for the person who updates: what they will notice and what they have to do. Write them after the tag, from the merged pull requests, and read each line as someone who never saw the code.

- One line per change, said from the user's side: "Search finds an item by its number", not the title of the pull request. Route, tool and file names belong in `## Server`, which self-hosters and authors of agents read.
- Always say what an update costs: a migration, and that the older version does not start on the migrated database, so the backup from `update.sh` is the way back; which server version the apps need and what waits until the server has it; something that happens once, such as a full sync on the first launch; a deploy file that `update.sh` does not copy and has to be copied by hand.
- Say what a security fix closes, plainly: what could happen before, and who could do it.
- Leave out tests, CI, refactors and review notes. The list of pull requests is below them for anyone who wants more.
- The Mac notes start with the download line (see an earlier release). The same text shows in the update window of the installed app, so it has no headings and no links to pull requests.
- No introduction and no closing line. A release with three changes gets three lines.

## Migrations

- A committed migration is never edited: every schema change is a new file in `server/migrations/`. sqlx compares each file's SHA-384 with the one in `_sqlx_migrations`, and a server with an edited migration does not start on any database made before the edit.
- sqlx runs a SQLite migration in one transaction, where `PRAGMA foreign_keys` cannot be switched off. To make a table again that other tables point at, do it as `0002_project_delete.sql` does: `PRAGMA defer_foreign_keys = ON`, copy the rows aside, drop the table, create it, and put the rows back before the migration ends. `0006_owner.sql` shows how to change a key that other tables point at, and how to lift the activity log's append-only guard for one change.
- Try a new migration on a copy of a database with rows in it before it is committed, and say in the pull request how.

## Agent tools

- A new MCP tool goes into `server/src/agent/tools.json` (name, description, input schema, annotations) and `tools.rs` (what it does), with the same call in `cli.rs`. A tool with `readOnlyHint` needs the read scope, any other the write scope. The tool descriptions and `instructions.txt` are what an agent reads, so keep them short, exact and free of names.
- `schema.rs` checks the arguments against the input schemas. It knows the keywords and the patterns that `tools.json` uses; a new pattern needs its check there, or the tool list refuses to load.
- The protocol is rmcp's (`server.rs`): do not answer MCP methods by hand. `hosted.rs` guards the door before rmcp and hands the caller to it in the request's extensions.
- The hosted endpoint calls the API router in process with the caller's token (`Client::local`). Keep it that way: a tool that reads the database itself would skip the scope checks and the hidden filter.
- `server/tests/agent.rs` runs every tool, the hosted endpoint's HTTP rules, the stdio server and the CLI against a scratch server and compares each answer with `server/tests/fixtures/`. Add steps for a new tool. When what an agent should see changes on purpose, record again with `PENDENZ_RECORD_FIXTURES=1 cargo test --test agent` and read the fixture diff before committing it.
- No agent token may approve or pair a device, and no agent sees a hidden row. Keep it that way in every new tool.
- The skill `agent-loop` is `server/src/agent/skills/agent-loop/SKILL.md`, compiled in and served by `skills.rs`. It names tools and their fields, so a change to a tool updates it in the same change: `skills.rs` checks every `tool {json}` example in it against the input schemas, and `agent_loop` in `server/tests/agent.rs` walks one item through the flow it describes. Keep it free of names and of any one setup, like the tool descriptions. The fixtures hold its size, so an edit to it records them again.

## The push relay

- `relay/` is plain JavaScript without runtime dependencies. It can only send the fixed "sync now" push: keep the payload and the topic out of the caller's hands.
- It reaches APNs only when deployed, not under `wrangler dev`, because the local runtime speaks no HTTP/2. Locally, point `APNS_ORIGIN` and `APNS_SANDBOX_ORIGIN` in `relay/.dev.vars` at a stand-in.

## Working on the app

### Building

- Swift is formatted with SwiftFormat (the rules are in `.swiftformat`). Run `pnpm format:swift` before a commit; CI runs `swiftformat --lint .` and builds the app for the iOS Simulator and the Mac without signing (`.github/workflows/apple.yml`).
- Build with `xcodebuild -project apple/Pendenz.xcodeproj -scheme Pendenz -destination 'platform=iOS Simulator,name=iPhone 18 Pro' build`, and with `-destination 'platform=macOS'` for the Mac. A new Swift file under `apple/Pendenz/` joins the app by itself, one under `apple/PendenzWidgets/` the widget extension, one under `apple/PendenzShare/` the share extension, one under `apple/Shared/` the app and the widget extension, and one under `apple/ShareDrops/` the app and the share extension; the project file is only edited for build settings. Both targets have the main actor as the default, so a type in `Shared/` means the same in each.
- The team stays out of the project file. Pass `DEVELOPMENT_TEAM=<team>` on the command line or set it in Xcode locally.
- Do not pass `CODE_SIGN_ENTITLEMENTS` or `PRODUCT_BUNDLE_IDENTIFIER` on the command line: a setting given there reaches both targets, and the widget extension would get the app's entitlements or the app's bundle ID. Use the project's own settings: `PENDENZ_BUNDLE_ID`, from which the extension's ID (`<id>.widgets`) and the app group (`group.<id>`) follow, and `PENDENZ_MAC_SIGNING` (`adhoc` or `team`).
- A Mac build is signed ad hoc unless `PENDENZ_MAC_SIGNING=team`. That one setting switches both targets to "Apple Development" and gives each its Mac entitlements file (`Config/PendenzMac.entitlements`, `Config/PendenzWidgetsMac.entitlements`): push for the app, and the app group that the app and its widget share. An ad hoc build with those entitlements does not launch, which is why they are off by default.
- `PENDENZ_MAC_SIGNING=developerid` is the build that goes out as a download. It is signed like `team` and the export signs it again with Developer ID (`apple/release-mac.sh`). Only this mode compiles the updater (`#if SPARKLE`, `Model/Updater.swift`) and gives the app `Config/PendenzMacDeveloperID.entitlements`, which adds the mach-lookup exception that Sparkle's installer needs in the sandbox. Every other build carries Sparkle but leaves it switched off, so a development build never replaces itself with a release.
- Sparkle comes through Swift Package Manager, for the Mac only (a platform filter on the app target), pinned in `Package.resolved`. Under the hardened runtime an ad hoc app refuses to load a framework with another signature, so an ad hoc build turns library validation off (`PENDENZ_MAC_NO_LIBRARY_VALIDATION_adhoc`); the signed builds keep it on.
- An ad hoc build is a new app to the Keychain after every rebuild, so a paired ad hoc build asks for the login password on its first launch and shows no window until it is answered. A build signed with a team keeps its identity. Develop on the Mac with `-apiURL` (a Debug build; a Release build ignores it), and delete a test pairing with `security delete-generic-password -s <bundle id>.pairing`.
- To try a Mac build next to a copy you use day to day, give it another bundle ID (`PENDENZ_BUNDLE_ID=<id>.dev`) and its own `-derivedDataPath`. Under the same bundle ID a build shares the sandbox with the other copy, and launched with `-apiURL` for another server it empties that copy's local store, waiting changes included.
- For a real device, the app group has to be registered for your team in the developer portal and turned on for both app IDs; `xcodebuild` with an API key does neither. Without it, a device build fails with "doesn't match the entitlements file's value for the com.apple.security.application-groups entitlement". The Simulator and an ad hoc Mac build need nothing registered.
- The app icon is the Icon Composer document `apple/Pendenz/AppIcon.icon`. `node apple/icon/generate.mjs` redraws its layers and keeps `icon.json`; `--json` rewrites `icon.json` too, which discards glass settings changed in Icon Composer. `node apple/icon/render.mjs` renders the appearances into `apple/icon/out/`, which is not committed. `docs/icon.png` is the README's copy of `out/Default.png` at 256 pixels; renew it when the icon changes. In `icon.json`, the appearance `tinted` is the mono look behind both the clear and the tinted icons, and dark layers vanish there, so every ink layer gets a white fill for it.

### Launch arguments

- The app uses the server it is paired with. A Debug build launched with `-apiURL <url>` skips pairing and talks to that server without a token, which only a server in local mode accepts. To pair with the local server, enter `http://127.0.0.1:8080` and a code from `cargo run --bin pendenz -- pairing-code`.
- `-tab reminders|tasks|notes|agents` opens the iPhone layout on that tab and `-tab search` on Tasks with its search field focused (the iPhone layout searches items there, with no tab of its own), `-place reminders|inbox|notes|completed|trash|agents` opens the sidebar layout on that list (`-place trash` or `-place completed` next to `-tab tasks` opens that list on the iPhone), `-note <id>` opens a note, `-quickAdd YES` opens the iPhone quick add and `-item <id>` opens an item's detail on every layout, which helps for screenshots with `xcrun simctl io booted screenshot`. `-projectOrder name|added|edited` sets the order of the projects and `-projectsExpanded NO` folds them in the sidebar.
- The tab of the iPhone layout is kept per window in `@SceneStorage`. The launch argument `-tab` is read from the argument domain into a state of its own (`launchTab` in `TabShell`): a value written to scene storage at launch is overwritten when the scene is restored. The Tasks tab keeps its open list in `@SceneStorage` (`tasksPlace`) and restores it after the first draw; a window launched with `-tab` neither restores nor saves it.

### Store, sync and the outbox

- Screens read from the `Store`, never from a request of their own. Every change goes through the outbox in `Store` (`enqueue`), never straight to the API, so it also works without a connection.
- A local ID (below zero) is given to an item or note until the server answers. Never reuse one within a launch: `serverIDs` and `noteServerIDs` keep leading the old ID to the row it became.
- A project has no local ID: the app makes its ID from the name (`Project.makeID`) and sends it along, and the server accepts it. A project is drawn with `store.symbol(for:)` or `project.symbol`. Read projects through `store.projects`, which leaves deleted ones out and is sorted by name; the sidebar and the Tasks tab list `store.orderedProjects`, which follows the chosen order.
- Finished items are not in memory at launch. `store.loadCompleted()` reads them from disk when Completed opens, as `loadTrash()` does for the trash. The order of a list is `store.itemOrder(for:)`, kept per list in UserDefaults under `itemOrders`.
- A new field on the stored rows (`StoredItem`, `StoredNote`) gets a default value, and `LocalStore.format` is raised with a pass in `load` that fills it in for the rows already on disk.
- Keys in API JSON are snake case, keys on disk are plain. Do not put a key strategy on the disk encoder: names such as `itemID` do not survive the round trip.
- Use `url.path(percentEncoded: false)` for `FileManager` calls. `url.path()` encodes the space in "Application Support", and the file then looks missing.
- A file waits for its upload as a copy in `Application Support/WaitingFiles`, written before its outbox entry, sent from the disk and deleted only after the entry is gone from disk (`finish`); copies of the server's files lie in `Caches/Files` under their SHA-256 (`AttachmentFiles`). Screens get both through `store.file`. The app finds the file its upload became by the upload ID, never by the hash.
- A photo is a file too: `store.addImage` scales it with `Pictures.scaled` (2048 pixels, JPEG, no EXIF) and queues it as `addFile` with its width and height. A chosen or dropped file that is no picture is never changed.
- The largest file is set in Settings straight on the server (`Session.setFileLimit`), like the device routes, not through the outbox. The last limit the server confirmed is kept per server in the store.
- The pairing lives in `Session`, which owns the `Store`: no pairing, no store, and the app shows `PairingView`. The token is in the Keychain (`Keychain.swift`), never in UserDefaults or on disk. Only `Session` and the settings (`DeviceSections` in `SettingsView.swift`) talk to the device routes.
- Raise `ServerVersion.minimum` (`Model/ServerVersion.swift`) to the server release that has it whenever the app starts to send a new route, method or field. A change that an older server refuses then waits in the outbox, with the changes that depend on it, and the app says that the server needs an update; without the raise the change is dropped as refused. The exception is a route the app calls straight, outside the outbox, and offers only when the server shows it has it, as the job description on the Agents screen does with `job_descriptions`: an older server shows the screen without it. Every server answer names its version in the `Pendenz-Version` header (`response_headers` in `server/src/main.rs`).

### Reminders, notifications and push

- `Reminders.schedule` takes `isCurrent` (`store.isCurrent`): only with it does it remove a notification that is already shown, because an item that is missing from a store that is still loading may be open on the server.
- An action on a notification is carried out by `Session` (`carryOut`), which sets `Reminders.shared.onAction` in its `init`: the system can start the app in the background for an action, where no view exists. Schedule the reminders before the sync there, because the app may be ended right after the handler returns.
- The notification delegate methods in `Reminders` stay on the main actor, never `nonisolated`: Swift calls the system's completion handler where the async method ends, and UIKit's handler for a tap that opens the app asserts the main thread. Off it, every tap on a notification crashed the app. `testReminderFires` (app in the background) and `testPairsShowsDevicesAndUnpairs` (app not running) tap one.
- A push and the push token reach the app through the app delegate in `Push.swift`, which hands them to `Push.shared`; `Session` sets `onToken` and `onPush` in its `init`, for the same reason as `onAction`. The token registration is not a write of the outbox. The Simulator gives no push token, and `simctl push` refuses a push without visible content, so the push path can only be tried on a real device. Apple delivers a silent push when it suits the device, which can take minutes.

### Locked notes

- Locked notes are not in the Notes list. They are in Locked Notes, the first row there, which is `NotesView` with `showsLocked` over Notes (`navigation.isInLockedNotes`). Every way to a locked note, the row, Spotlight, Shortcuts and `-note`, goes through `Navigation.openLockedNotes`, which asks once and sets the area and the note only after the answer. `lockClosed` takes the window out again when the lock closes, and `openNoteLockChanged` moves it with the open note when that note is locked or unlocked, here or on another device.
- New Note in Locked Notes keeps the window there (`Navigation.writeNote`), and the editor of Locked Notes (`locksNewNote`) sends the note with `locked` in its create, never as a create followed by a lock. `NewNote` sends `locked` only when it is true, so a create that an older build queued keeps its body for its idempotency key.
- Every screen that shows text of a note has to ask `NoteLock.shared.isOpen` first for a locked one: Locked Notes lists nothing while it is closed, a row elsewhere (Trash) shows no preview, the search of Notes leaves locked notes out, and the editor shows the placeholder.
- `NoteLock` closes when the app leaves the front, and ignores that while the system asks for the face or the finger, because its sheet takes the front too. In the Simulator the system may ask for a passcode that a script cannot type; to see the opened state there, add a temporary launch-argument hook that sets `isOpen`, and remove it before committing.

### The note editor

- `NoteTextView` (UITextView and NSTextView on TextKit 2) shows the markdown of a note formatted, while its characters stay exactly the stored text. Formatting is attributes only (`NoteTextStyle`): marks are folded with a clear color and a negative kern, never removed. Never write the text from what is drawn, and never touch `layoutManager`, which drops the view back to TextKit 1.
- How a line reads is `NoteMarkdown`, what a key or a format command writes is `NoteEditing`, both plain functions over `NSString` in UTF-16 units. Every change the editor makes goes through the text view's own undo path (`replace(_:withText:)` on iOS, `shouldChangeText`, `replaceCharacters` and `didChangeText` on the Mac), so Undo takes it back.
- The boxes and bullets are views over the folded marks (`NoteRowView`), placed from the layout of the visible text. A box tap changes one character and does not bring up the keyboard.
- Run `apple/notetext-test.sh` after a change to either file: it compiles them with the tests in `apple/NoteTextTests/` and checks the round trip, the list rules and the formats without a simulator. A form of markdown that agents write and the editor should leave alone gets a check there.
- The format commands (`NoteFormatControls.swift`) are a bar over the keyboard on the iPhone layout, the toolbar on the sidebar layout, and the Format menu, enabled through `focusedSceneValue(\.noteEditor)` only while a note's text has the keyboard. Shift-Command-T stays Due Today, so Title has no shortcut.

### Agents

- The Agents screen reads `AgentBoard`, which `Session` makes and ends with the store. It asks `GET /api/agents` directly, like the device list, at launch, on each return to the front and every 30 seconds while the screen is open, and keeps the last answer in `Caches/Agents/` per server. A 401 there ends the pairing; the cache is deleted when a pairing ends.
- The screen is offered once an agent has sent a report (Settings, Agents, Show Agents: Automatic, Always, Never). Waiting for You and Working On come from `agent_stage` on the items in the store, not from the report.
- Color on that screen carries state only: green fine, orange from 75 %, red for a failure or from 90 %, grey for idle or stale.

### Widgets

- The widget extension reads one file and nothing else: `Widgets.json` in the app group's folder (`WidgetFile` in `Shared/`). `Store.feedWidgets` writes it at the end of `publish` and when an order changes, and `WidgetFeed` skips the write and the reload when nothing changed, because a reload asked for in the background counts against the widgets' daily budget. Whatever a widget should show goes into `WidgetSnapshot`; never give the extension a token or a request of its own. `Session` removes the file when the pairing ends.
- The tick on a widget's row is `CompleteItemIntent` in `Shared/`. It runs in the app's process (`allowedExecutionTargets` is `.main`), where `Session` carries it out through `WidgetActions.complete`. It carries the due date its row showed: for a repeating item `Session` syncs first and completes it only when that is still the item's date, because completing moves such an item on and a widget can be behind. A row with an ID below zero gets no tick and no link. Keep both when a widget gets another action.
- To try the widget in the Simulator, pair the app with a scratch server in token mode. With `-apiURL` it does not work, because the system starts the app for a tick without launch arguments. After a build, install the app with `xcrun simctl install`, since `xcodebuild test` only installs it when a test launches it. The system lists a newly installed extension's widgets about ten seconds after the install.

### The share extension

- The share extension is `apple/PendenzShare/`, for iPhone and iPad only: its embed and its dependency carry an iOS platform filter, so the Mac app has no appex. The drop format is in `apple/ShareDrops/`, a folder that joins the app and the extension, not the widget extension; the extension does not get `apple/Shared/`, which holds App Intents.
- The extension holds no token and makes no request. It leaves a drop in the app group, and `SharedDropsIntake` moves it into the outbox with `Store.addShared`, in one save with its pictures and its receipt (`StoredShare`). Keep the deletion of the drop in the same main-actor turn as that save, before any `await`: otherwise a sync can send the item while its drop still waits to be queued again.
- A real device needs the app group turned on for `<id>.share` in the developer portal, as for the widget. To try it in the Simulator, launch the app once (with `-apiURL` or paired) so it writes `Pairing.json`, then share from Safari or Photos; the drop lies in `xcrun simctl get_app_container <udid> <bundle id> group.<bundle id>` under `Shared/` until the app opens.

### Siri, Shortcuts, Spotlight and the control

- The actions are in `apple/Pendenz/Intents/`. They reach the store through `Session.current`, which the app makes at launch, also a launch in the background. An action that reads or acts on rows takes the store from `Session.freshIntentStore()`, which syncs once for a few seconds when the launch has not synced yet, and one that changes something ends with `Session.settleIntent`, which waits for the server for eight seconds at most. Keep both, and keep every change on the outbox. An entity query that lists items, notes or all projects takes its store from `Session.listingIntentStore()` instead, which lists nothing while the device is locked (resolving a saved or spoken project does not, so Add Item and Add Note work hands-free), and an action that shows rows sets `authenticationPolicy` to `.requiresAuthentication`.
- Entities and queries are `nonisolated`, so their properties are `@ComputedProperty` over plain `let` fields: `@Property` cannot be used in a `nonisolated` struct. An intent with `@Parameter` cannot be marked `nonisolated`, and a type that conforms to `AppEntity`, `EntityQuery` or `AppIntentTimelineProvider` has to be. Use the full type names `EntityQueryProperties` and `EntityQuerySortingOptions` in `ItemQuery`.
- An entity offered to a picker or a search has an ID above zero, since a shortcut may keep it. A note entity carries no text that Shortcuts can read, so the lock holds.
- What an action wants shown goes through `OpenRequest`, and `RootView.takeRequests` carries it out. On the Mac only the window with `appearsActive` takes a request. On the iPhone layout a list asked for from outside goes through `navigation.requestedPlace`, never `navigation.place`.
- `SpotlightFeed` runs every call to the index in one queue. A locked note is indexed by its title alone, and until `store.isCurrent` only locks are passed on. The push handler, the notification actions and `settleIntent` call `flush` before they return. Empty the index when a pairing ends (`clear`).
- The control's intent `NewItemIntent` is in `apple/Shared/`, because the control is declared in the widget extension and carried out in the app.
- The menu of the app's icon is `UIApplicationShortcutItems` in `Config/Info.plist`, and the type of each entry is a case of `QuickActions.Action`. The system hands a chosen action to the scene delegate only, so the app delegate names `SceneDelegate` for every scene. On the sidebar layout quick add waits half a second first: a popover that opens before its toolbar button exists crashes.
- To try an action without a finger, add a temporary function that sets the intent's parameters and calls `perform()`, call it from a `.task` in `RootView` behind a launch argument, and write what it finds to `Documents/probe.txt`. `Metadata.appintents/extract.actionsdata` in the built app lists the actions, entities and phrases the system will see. Remove the hook before committing.

### Quick capture on the Mac

- The menu bar item, the global shortcut and their panel are `MenuBarCapture` (`Views/MenuBarCapture.swift`), made by the Mac app delegate and alive as long as the app; the shortcut is `HotKey` (`Model/HotKey.swift`, Carbon, no permission). The panel shows `QuickAddView` for the inbox, so it writes through the outbox like quick add in a window. Keep it a non-activating panel: activating the app would bring its windows in front of the app the person was in.
- The menu bar icon is `MenuBarIcon` in the asset catalog, drawn by `swift apple/icon/menubar.swift` from the shapes of the app icon. Draw it again when the icon changes.
- To try it, launch a Mac build with `-apiURL`, click the item in the menu bar or press the shortcut. A synthetic key press (a `CGEvent` posted to the HID tap) reaches the shortcut too, but it goes to whatever has the keyboard when the panel is not open, so make a harmless app the front one first.

### Look and feel

- The app is black and white. Color is kept for state: red for overdue, one more for the agent later.
- The lists of the sidebar layout, on the Mac and the iPad, have no separators (`.sidebarListLook()` and `.sidebarListRows()` in `Views/Look.swift`, which follow `usesSidebarLook`, set by `SidebarShell` alone). The iPhone layout keeps its lines, also on an iPad in a narrow window. On the Mac the selection is rounded and inset from the edges, and a section's title is its first row (`ListSection`), because the list pins the top header with a hard line under it; the iPad keeps a header, in a smaller font. The foot of the sidebar is two capsules of glass that rows pass under, on both (the iPad keeps its gear in the toolbar). On the Mac the toolbar has no bar of its own and the item inspector sits on the list's ground. Glass only on floating controls, never on the content. The Mac's settings window is `MacSettingsView`: a sidebar of panes with gray icon tiles, each pane a grouped form built from the same sections as the settings sheet of iPhone and iPad (`SettingsView.swift`), so a new setting goes into a section both use.
- The tint is white in dark mode and the system draws selected or filled controls with white text. Check every new selected, filled or prominent control in dark mode on iPhone, iPad and Mac.
- The app asks only before what cannot be taken back (unpairing, revoking a device, deleting a project, removing an attachment), and always with an `alert` that has the red action and Cancel. The trash never asks, because "Put Back" undoes it. Do not use `confirmationDialog` for a yes or no: since iOS 26 it is a bubble that grows out of the view it is attached to, without Cancel. It is for a choice between several ways to go on, attached to the control that asks.

### Trying things without a finger

- To exercise the store without taps, add a temporary `.task` in `RootView` that calls it from a launch argument, check the result with `curl` and `sqlite3` on the simulator's `default.store`, and remove the hook before committing.
- SwiftUI text fields on the Mac do not take a value set through accessibility. To fill the pairing form from a script, use a temporary launch-argument hook.
- Do not send keystrokes to the Mac with System Events: they go to whichever app is in front. Use accessibility actions aimed at the process (`tell process "Pendenz" to click menu item ...`), and note that a popover closes when the app is not in front.

## UI tests

- `apple/uitest.sh` builds the server, starts one in local mode with seeded items on port 8792 and one in token mode with a fresh pairing code on 8793, and runs the `PendenzUITests` target in the Simulator. `apple/uitest.sh "Pendenz iPad"` runs it on an iPad simulator of that name, and a second argument names one test. Without the script's environment every test is skipped, so a plain `xcodebuild test` does nothing.
- Two runs can go side by side, each from its own checkout, with its own ports and its own simulator: `PENDENZ_UITEST_LOCAL_PORT=8794 PENDENZ_UITEST_PAIRED_PORT=8795 PENDENZ_UITEST_SIMULATOR="iPhone 18 Pro Max" apple/uitest.sh`. The first argument wins over `PENDENZ_UITEST_SIMULATOR`. The script stops when one of its ports is in use, also when another run takes it while this one builds, and each run removes the app from its simulator before it starts.
- On the iPhone they cover swipes, the long-press menu, reordering the inbox by drag, a reminder that fires as a notification and a tap on it that opens its item (with the app in the background and not running), a note turned into an item, a description with line breaks, pairing, the device list and unpairing, the trash, deleting a project, and a page shared from Safari to the inbox. On the iPad: a row dragged onto a project and onto Reminders in the sidebar.
- While a context menu is open the simulator never reports the app as idle, so every step of a test waits a minute there. Keep such a test to one tap in the open menu, and do not tap "Complete": that is also the label of every row's circle.
- Not covered: text dropped from another app between two rows, and everything on the Mac, where the test target does not build.
- The UI tests are slow. Run them once at the end of a change, not after every edit.
- To see what a test did, run it with `PENDENZ_UITEST_FRAMES=<dir>`, which saves a screenshot about once a second and stops with the script. Never start a screenshot loop of your own in the background: one that outlived its run filled the disk with 54 GB of frames. Delete the frames when you are done.

## Rules

- Agent tokens never get the approve scope, and an agent never sees a hidden row.
- Ask before changing a decision recorded in `docs/design.md`, and update it in the same change when a decision does change.
- All code, names and comments are in English.
