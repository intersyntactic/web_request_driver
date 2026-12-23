# Word documents on files (r4.1)

How a `.docx` is fetched, read, written and sent once the web driver only
makes web requests. Version numbers are proposals; Nick decides them.

## Nick's rulings (23 Dec 2026, AEDT)

- 22:49 "I meant 1": the driver knows no docx reader.
- 22:55 "the web request driver makes web requests".
- 23:01 no bodies in the logbook: "then the logbook stores the contents of
  potentially sensitive files, forever".
- 23:04 "A RAM-only file, deleted when the trajectory closes: OK".
- 23:04 "don't ship the middle-man version then rip it out": web driver
  0.21.0 never ships.
- 23:06 "is_docx_tools shouldn't know about network requests.
  share_point_connector will do both".
- 23:07 r4.1 does not ship without `.docx`.

## The shape

Four steps, each its own action, its own flight rule and its own outcome.
No program knows the others exist; the bytes pass through two folders.

| Step | Tool (package) | Runs in | Reads | Writes |
|---|---|---|---|---|
| fetch | `fetch_file` (share_point) | web driver | the site | `fetched/<suit>/<sha256>` |
| read | `read_docx` (is_docx_tools) | program driver, `docx_to_text` | `fetched/` file on stdin | one JSON line: a text window |
| write | `write_docx` (is_docx_tools) | program driver, `markdown_to_docx` | Markdown on stdin, as text | stdout hashed into `built/<suit>/<sha256>` |
| send | `put_file` (share_point) | web driver | `built/` file | the site |

The model chains them: `fetch_file` answers a hash, `read_docx` takes it;
`write_docx` answers a hash, `put_file` takes it. No tool needs TEL; a
combined tool would be Nick's choice, in TEL.

## The folders and their lifecycle

Keyed by suit slot. A suit holds one trajectory at a time, so a suit's
folders are that trajectory's.

- `/run/is-<agency>-fetched/<agency>-suit-<i>/`: owner
  `is-<agency>-web-driver`, group `<agency>-program-driver-suit-<i>` (that
  user's own group, no other members), 2750. The web driver writes, the
  program driver reads.
- `/run/is-<agency>-built/<agency>-suit-<i>/`: owner
  `<agency>-program-driver-suit-<i>`, group `is-<agency>-web-driver`, 2750.
  The program driver writes, the web driver reads.
- The suit itself, and so every program and the file driver, has no access
  to either: the suit's program units carry `InaccessiblePaths` on both
  roots. The program driver's user never runs agent code.
- Files are 0440 and named by their sha256, written as temp, fsync, chmod,
  rename.
- **Made and removed by infra's root `<agency>-suit-files@<i>.service`**
  (oneshot, RemainAfterExit). `program-contained@<i>` and `program-open@<i>`
  carry `Requires=` and `After=` it, and it is `PartOf=` both. The deck
  chief already stops a suit's program units on TrajectoryClosed and
  MissionEnded, so the folders go at close; a new assignment starts them
  empty. No new deck-chief action, no new polkit rule, no path built from
  logbook data. Agreed by infra-57 and deck_chief at 23:07.
- Each agency's two folders are tmpfs mounts with `size=`; the built mount
  takes `usrquota` for a per-suit quota. A tmpfiles 7-day backstop covers a
  stop that never happened.
- The web driver never creates or deletes a folder: a missing folder is a
  refusal.

### Who can reach the folders

Only the web driver and the program driver, each enforced by the kernel.
A flight rule can only gate the paths a row names, and the runner and the
program run as the same user, so any access the suit had would be access
every program had: a script that opens the file itself needs no row
argument. So the suit has none. Nick accepted a wider reach at 23:25 on
23 Dec; this narrows it, and his flight-rules line below still holds but
no longer carries the boundary.

## Changes per repo

### web_request_vocabulary → is_web_request_vocabulary 0.14.0
Owner: session "Ward-shift handover between sessions" [e304b1].
- Remove `ProposedRequest.readingText`, `SuccessfulResponse.cutFromBody`,
  `GrantedRequest.sendingBuiltBody`, `ProgramRelease`, `BuildsBody`,
  `BuiltBody`, `ReadsText`, `TextCut`, `TextWindow`, `RequestBody.builtFrom`.
- Keep `fetchingToFile`, `FileByHash`, `SavesBodyToFile`, `SavedFile`,
  `Sha256`.
- `RequestBody` becomes sealed: text, or `BuiltFile(Sha256)`. A
  `BuiltFile` is looked up only in `built/`, so "send a fetched file" can't
  be said. Folds in held PR 45.

### web_request_driver → is_web_request_driver 0.22.0
Owner: web-request-driver. 0.21.0 is never tagged.
- Remove the reader client, `buildDocx`, `_bodyPrograms`,
  `DOCX_READER_SOCKET`, and the dependencies on is_docx_module and
  is_unix_socket_user_check.
- `fetchingToFile`: stream the body into `fetched/<suit>/`, hashing as it
  goes, up to the grant's `SavesBodyToFile.mostBytes` and a per-trajectory
  quota; record `SavedFile` (sha256, size, content type).
- A `BuiltFile` body: open `built/<suit>/<sha256>` with O_NOFOLLOW, refuse
  anything not a regular file of at most the grant's size, re-hash while
  sending, and stop on a mismatch.
- Trajectory to suit: the deck chief's users-assigned entry, read from the
  logbook.

### program_request_vocabulary → is_program_request_vocabulary 0.8.0
Owner: program_request_vocabulary; draft by program_driver.
- `Args` stdin becomes text or `FetchedFile(Sha256)`.
- A run may ask for "stdout is a built file": the outcome carries the
  sha256 and size, never the bytes.

### program_driver → is_program_driver 0.11.0
Owner: program_driver.
- For `FetchedFile`: the program driver (its own user, not the suit)
  opens `fetched/<suit>/<sha256>` with O_NOFOLLOW, reads it all, and checks
  the sha256 against the name before any byte reaches the program. It then
  sends the bytes to the runner over its own socket, and the runner feeds
  them to stdin. The program never learns the hash, so this check is the
  program driver's alone.
- For a built-file stdout: the runner sends the program's stdout back to
  the program driver as bytes. On exit 0 the program driver hashes it and
  writes `built/<suit>/<sha256>` (temp, fsync, chmod 0440, rename). On any
  other exit nothing is written, and the program's one stderr line is
  rendered through the same closed refusal schema. A refusal can never
  become a built file.
- The runner–driver frames become binary-safe. That's program_driver's own
  wire, not a shared vocabulary.
- The time limit is the runner's, set by the flight rule's row; a program
  may also keep its own.
- No path appears in any `Args`.

### docx_module
Owner: docx-module-65.
- `is_docx_reader` 0.3.0 becomes `docx_to_text` in the programs folder. Its
  stdin is the file, its args are only `--offset O --max-chars M`, and it
  prints one JSON line: a window (text, start, end, total, release) or a
  refusal as an identifier plus an optional line. Never prose.
- `is_docx_writer` 0.1.0 (new, packages/writer/) becomes
  `markdown_to_docx`. Markdown comes in on stdin. It exits 0 only with a
  whole `.docx` on stdout. On a refusal it writes nothing to stdout, prints
  `{"refused":"<identifier>","line"?:N,"release":…}` on stderr, and exits
  non-zero.
- Each program caps its own stdin: the reader at `DocxLimits.inputBytes`,
  the writer at `PlainDocument.maxMarkdownChars`.
- `is_docx_tools` 0.2.0: `read_docx` and `write_docx` are program runs with
  no network. 0.1.0's read_docx and write_docx (a fetch with readAs, a PUT
  with a built body) are withdrawn.
- The release is the program's own package and version
  (`{name: "is_docx_reader", version: "0.3.0"}`, `{name: "is_docx_writer",
  version: "0.1.0"}`), an output field for the record. Each program pins
  is_docx_module exactly (no caret), so its version fixes all the code that
  ran. The programs folder pins what runs, and infra builds each binary
  from `is_docx_reader-v0.3.0` / `is_docx_writer-v0.1.0`.

### share_point_connector
Owner: share_point_connector.
- `fetch_file` (GET to a RAM file; returns the hash, size and type), with
  the extension pinned per tool in the grant's pattern.
- `put_file` (a create-only PUT of a `BuiltFile`), and `list_folder`.
- Its own readingText-based read_docx goes.

### flight_rules → is_flight_rules 0.33.0
Owner: flight_rules.
- Remove the `readsText` grant on fetch rows and the `createFromBuiltBody`
  row kind.
- A fetch row may carry `savesToFile: N bytes`, opt-in and capped at
  `SavesBodyToFile.largestCap`.
- A create row may take a `BuiltFile` body up to N bytes. The pinned
  create pattern stays as is.
- Program rows: `docx_to_text` with stdin a `FetchedFile` and args only the
  window flags, and `markdown_to_docx` with stdin text up to N bytes and
  stdout a built file up to M bytes. Each row sets the run's time limit.
- No program row may take, as an argument, a path outside the suit's home.
  The folders are out of the suit's reach anyway (see "Who can reach the
  folders"); this line keeps rows from naming anything outside the home.

### flight_director → is_flight_director_entries 0.5.0
Owner: flight_director.
- `allow.dart` and `decide_reach.dart` drop `ReadsText` and `BuildsBody`,
  and carry `SavesBodyToFile` and the `BuiltFile` size cap instead.
- Program allows carry the stdin source and the stdout-to-file cap.

### agent_loop → is_agent_loop_entries 0.5.0
Owner: agent_loop.
- `tool_calls.dart` `textResult` (the window and the `…` lead) moves from
  a web fetch's `cutFromBody` to the outcome of a `docx_to_text` run.
- A `SavedFile` outcome renders as hash, size and type, never as bytes.
- Open for agent_loop: whether the loop renders the reader's JSON line
  itself, or the window becomes a typed run result in
  program_request_vocabulary so the loop knows no program by name. I'd do
  the second.

### infra
Owner: infra-57, task 483.
- `suit-files@<i>` and its Requires/PartOf wiring, two tmpfs mounts per
  agency, and the tmpfiles backstop.
- The web driver gets ReadWritePaths on fetched/ and ReadOnlyPaths on
  built/, and loses DOCX_READER_SOCKET. The program driver's unit gets
  read on fetched/ and ReadWritePaths on built/. program-open@ and
  program-contained@ get InaccessiblePaths on both roots.
- `docx_to_text` and `markdown_to_docx` go in the programs folder, built from their
  tags. The is_docx_reader socket units go.
- A deploy test: no web-driver user is in any suit group or another
  agency's group.
- Known gap: one-user boxes (suit = root) need a root case in the template.

## Order

1. Vocabularies: web_request 0.14.0, program_request 0.8.0.
2. flight_rules and flight_director entries on those.
3. Drivers and programs: the web driver, program_driver and docx_module.
4. Tools: is_docx_tools and share_point. agent_loop's rendering.
5. infra units, then deploy after Nick's go.
