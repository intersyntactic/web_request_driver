# Changelog

## 0.24.0

- The body of a response refusing a request that changes something is no
  longer logged. A site can repeat what it was sent, and an approval card's
  buttons carry secrets. The log has the status and the reason at the
  account's `refusedBecause` field, when that is a code word: letters,
  digits, `_`, `-` and `.`, at most 48 of them. A GET's refusal is logged as
  before.
- `UnsuccessfulResponse.refusedBecause` is a `SiteReason`, so an outcome's
  reason is such a code word or none, for a GET too: a longer one is dropped
  whole, where before it was cut at 200 characters.
- A post is taken as the web requests its grant is sent as:
  `PostToTake.sending`, a `PostSentAsWebRequests`, replaces `granted`, and
  `postInOrder` takes one. An approval card is a post like any other. A post
  that is bodies for a conversation is logged and not taken.
- A notice that something was refused is taken and posted as a post is, from
  the flight director's `RefusalNoticePermission`. Its outcome names the
  entry that asked for the notice, so `WebActionToTake.asked` replaces
  `proposed`.
- When a token is refused, its service's answer is no longer logged, nor its
  `error` recorded as it came: the request carries the account's secret, and
  an answer can repeat it. The log has the status, the error when it is one
  OAuth 2 lists, and Microsoft's `error_codes`. The outcome has the status and
  that error. Microsoft's explanation and trace id are no longer kept.
- On the r5 versions, with driver names from is_driver_vocabulary ^0.1.0.

## 0.23.0

- The driver takes its work from the logbook alone. Serving requests on a
  Unix socket is gone: `WebRequestDriver`, and the service's
  `WEB_REQUEST_DRIVER_SOCKET` and `WEB_REQUEST_DRIVER_CALLER`. The service
  exits 78 when `DRIVER_NAME` is unset, where before it served the socket.
- No longer on is_unix_socket_user_check.

## 0.22.3

- The suit folders a web action's requests use, fetched and built, are
  held open before its take is sent (`PreparingDriverUnitTakeLoop` with
  `HoldsWebActionFolders`), not when it is carried out. A take that lands
  shows the trajectory was open after the folders were opened, so they
  are its own. Before, a suit handed to the next trajectory between the
  take and the open could have that trajectory's built file sent, or a
  body saved into its folder.
- A folder that can't be held refuses the action before its take: the
  outcome is `NothingRan`, and nothing is sent.
- `WebRequestSender.holdFoldersFor`, `holding` and `carryOutHolding`;
  `carryOutWebRequest` holds a request's folders itself, for the socket.
  `SuitFiles.holdBuilt` and `holdFor`; `readBuilt` takes a `BuiltFolder`;
  `FolderHold`, `HeldSuitFolder` and `HeldSuitFolders` replace
  `FetchedFolderHold`. `takeLoopOfAllowedWebActions` takes a
  `WebRequestSender`.
- On is_driver_unit_take_loop ^0.9.2.

## 0.22.2

- An agency's fetched or built folder is opened only to pass through it
  (`FolderHeldOpen.passThrough`), then the suit's folder inside it as
  before. Infra mounts the agency folder root's and 0711, so opening it
  to read failed with "Permission denied", and 0.22.1 refused every save
  and every built file.
- `dart run tool/test_on_box_layout.dart` runs the suit-file tests as the
  web driver's own user against infra's owners and modes in a
  linux/arm64 container.
- On is_folder_held_open ^0.2.0.

## 0.22.1

- A body to be saved has its suit's fetched folder held open from before
  the request is sent, and is written and renamed inside that open folder.
  A folder removed and made again under the same path mid-fetch, as when
  the suit stops and starts for its next trajectory, gets nothing: the
  save stops partway. A folder missing or a link before the fetch is now
  `NothingRan`, with nothing sent, where before the fetch ran.
- A built file is opened inside its folder without following a link, so a
  link swapped in after a check is never followed; the README's known
  limit is gone.
- The saved file is made 0440 on its open descriptor, not by running
  `chmod`; `SuitFiles` no longer takes `setReadOnlyForGroup`.
- `SuitFiles.holdFetched` and `FetchedFolder`; `saveFetched` takes a
  `FetchedFolder`.
- On is_folder_held_open ^0.1.0.

## 0.22.0

- Saves a fetched body to a file: under a grant's `savesToFile`, a 2xx
  body goes to `/run/is-<agency>-fetched/<suit>/<sha256>` (written whole,
  made 0440, then renamed), up to the grant's cap and 256 MiB per suit,
  and the response names it (`savedFile`: sha256, size, content type),
  never the bytes or the path.
- Sends a built file: a `BuiltFile` body is read from
  `/run/is-<agency>-built/<suit>/<sha256>`, never through a link, checked
  against its name and the grant's cap before a byte is sent, and the
  checked bytes are what is sent.
- The folders are infra's; a missing one is a refusal. `SuitFiles` is
  passed to `WebRequestSender` and `WebRequestDriver.start`.
- Runs no program on a body: the reader client, the in-process builder,
  `DOCX_READER_SOCKET` and is_docx_module are gone.
- Re-exports no other package: import `UserId` from
  is_logbook_vocabulary and `Kernel` and `SocketUserReader` from
  is_unix_socket_user_check directly.
- `HttpResult` carries the response's content type. `OutgoingChange`
  carries bytes (`SentBody`).
- On is_web_request_vocabulary ^0.14.0, is_content_id ^0.2.1,
  is_trajectory_os_user_vocabulary ^0.4.0,
  is_web_address_vocabulary ^0.4.5 and is_flight_director_entries ^0.5.0;
  in development, is_flight_rules ^0.33.0.

## 0.20.0

**Breaking:** on is_account_vocabulary ^0.2.0, which replaces
is_sign_in_vocabulary: "sign-in" is gone, in the Dart API, on the wire and
in what the driver writes.

- `SignIn` is `Account` throughout: `Credential.load` gives a
  `Map<Account, Credential>`, and `WebRequestSender` and the socket driver
  take their accounts as one.
- A request's JSON names its `account` (was `signIn`), and a redirect
  refusal says `accountNotForOrigin` and `outsideAccountPins`, as
  is_web_request_vocabulary 0.13.0 writes them; a post's grant names
  `asAccount`, as is_conversation_vocabulary 0.14.0 writes it.
- The start-up line lists `accounts:`, and a refusal says `no account …`.
  The credential files and their names are unchanged: each in
  `$CREDENTIALS_DIRECTORY`, named for its account.
- On is_flight_director_entries ^0.4.0, and in development
  is_action_vocabulary ^0.4.0, is_agent_loop_entries ^0.4.0 and
  is_flight_rules ^0.32.0.

## 0.19.2

- On is_flight_director_entries ^0.3.0 and is_driver_unit_take_loop
  ^0.9.0, which carry is_trajectory_os_user_vocabulary 0.4.0: a suit and
  a suit's drivers are named with their agency. The web driver's own
  name, `web-driver`, is unchanged.

## 0.19.1

- On is_flight_director_entries ^0.2.0: reads its allows by the web
  driver alone. A decision is for this driver or not; the logbook now
  refuses a take of an allow to a suit's driver unless that suit is
  assigned to the allow's trajectory, so no driver filters by assignment.

## 0.19.0

**Breaking:** takes its allows from the flight director, and moves to the
newest version of every dependency for r4.

- Reads `flight-director-decision-on-action` entries through
  is_flight_director_entries' `FlightDirectorDecisionOnAction.readForDriver`,
  in place of is_airlock_api, which it no longer depends on. Nothing reads
  the airlock's kind any more.
- A post (was a reply) is any grant to post as web requests: under a web
  address, such as Teams', or with a pinned body, such as Slack's, which is
  now taken. Each response is read by the reading rule the grant carries,
  so the sign-in's `created` field no longer decides whether a post is
  taken, and `signInsThatCanReply` and the startup line's `replying as:`
  are gone. A post stops at the first message its rule doesn't read as
  posted, and its outcome is the rule's reading.
- `whatWouldFixIt` is carried through every outcome the driver rewraps.
- Text from a site that JSON can't hold (a noncharacter, or a lone
  surrogate written as a JSON escape) is kept with U+FFFD in its place, in
  a text body, the fields kept from a JSON body, a created id and a
  refusal's reason. Bytes are kept as they came. An outcome that still
  can't be written is recorded, on the logbook and on the socket, as
  stopped partway, saying so.
- Its own names say post, not reply: `ReplyToTake` is `PostToTake`,
  `Replied` is `Posted`, and `ReplyField`, a field in a response body, is
  `ResponseField`. `WebRequestTakeEntries` takes no `replyingAs`.
- A credential file and a response field are read through checked_json:
  a body it refuses (a number from 2^53 up, a key twice) gives no created
  id and no reason, and so does a body over 64 KiB, whose decode a site
  could make slow (field names that share one hash).
- A post stops at the first message whose id the grant can't take, and a
  post stopped with no message known to have posted records `done` as
  null. An outcome that can't be written as it was keeps a `NothingRan`
  as one, its reason cleaned.
- A kept whole number from 2^53 up is recorded as not fitting at its
  path (is_web_request_vocabulary 0.12.1), and a JSON body with an object
  of more than 512 keys is refused before it is decoded.
- Dependencies: checked_json ^0.7.6, is_conversation_vocabulary ^0.13.0,
  is_driver_unit_take_loop ^0.8.0, is_driver_version_check ^0.10.0,
  is_flight_director_entries ^0.1.0, is_logbook_client ^0.16.0,
  is_logbook_vocabulary ^0.11.0 (for is_logbook_format), is_node_vocabulary
  ^0.1.0 (for is_shapes), is_outcome_vocabulary ^0.5.0,
  is_unix_socket_user_check ^0.5.0, is_web_address_vocabulary ^0.4.2 and
  is_web_request_vocabulary ^0.12.1. `UserId` is exported from
  is_logbook_vocabulary. is_teams_module is no longer a dev dependency.

## 0.18.2

On exactly 0.18.1's versions.

- A 2xx whose id read cleanly but whose body then failed to keep (not
  UTF-8) counts as posted, like any clean 2xx, and the reply carries on;
  a reply keeps ids, never bodies. The body not kept is logged. An id
  read across a byte that isn't UTF-8 is no message id, so the reply
  stops there and names it in the reason, as before.
- `signInsThatCanReply` names the sign-ins a reply may be sent as: each
  whose credential names `created`. The service uses it.
- A reply as a sign-in the driver doesn't reply as is logged as exactly
  that, without claiming why.
- The startup line ends with `replying as:` and the sign-ins a reply may
  be sent as, or `none`.
- Every line about a response, a 2xx's included, names the origins it was
  redirected through after `via`, as 1xx, 4xx and 5xx lines did.

## 0.18.1

On exactly 0.18.0's versions. is_conversation_vocabulary ^0.9.0 moves
from a dev dependency to a dependency.

- Takes an allowed reply under its conversation's web address, such as
  Teams': posts each granted message in order as the grant's sign-in, and
  records each message posted by the id the sign-in's `created` field
  reads from a 2xx. A reply is taken only as a sign-in that names
  `created`; one as any other sign-in is refused before anything is sent.
- Nothing ran only while no message has posted and the stop says none
  did: nothing was sent, or a 4xx refused it. A 5xx, a redirect not
  followed, a request that went out unanswered, and a 2xx with no id may
  have posted, so the outcome stops partway, listing only the messages
  known to have posted. An id from a 2xx whose body didn't read is named
  in the reason, never listed.
- A reply with a pinned body, such as Slack's, is still not taken: its
  `"ok": false` covers both a refusal and a message that may have posted.

## 0.18.0

On is_web_request_vocabulary 0.7.0, is_outcome_vocabulary 0.3.0
(checked_json 0.6.0), is_web_address_vocabulary 0.3.0, is_airlock_api
0.39.0, is_logbook_format 0.5.2, is_driver_unit_take_loop 0.3.3,
is_driver_version_check 0.5.0 and is_logbook_client 0.12.0. A
0.17 driver and a 0.7 grant refuse each other, so this driver goes live
with the airlock that writes 0.7 grants.

- `bin/stopped.dart` is now is_driver_unit_take_loop ^0.3.3's
  `driver_process_stopped` main, the same stop hook 0.17.0 ships on 0.2.3.
- Both ways in apply the grant's body rule: a request over the socket,
  and an allow taken from the logbook.
- Under `KeepsJsonFields` the created id is read from the fields kept, so
  it comes back only when the grant names the sign-in's `created` field.

- A grant says what of a 2xx body comes back. Under `KeepsWholeBody` the
  body is kept as the request asked, as before. Under `KeepsJsonFields`
  the driver hands the body to `KeepsJsonFields.keepFrom` and keeps what
  it returns: a `TextBody` holding only the named fields, or a
  `BodyNotKept` (`BodyNotJson`, `BodyDoesNotFitFields`) with the status
  still answered and no created id. So a Microsoft Graph listing's
  pre-signed download links never leave the driver. A non-2xx answer is
  read as before.
- A refused redirect is a `HopRefused(why, to: site)` or a
  `NoHop(why)`; the reasons keep their names on the wire.
- An outcome whose finished steps are unknown is written with no `done`
  key, where 0.17 wrote `done: null`.

## 0.17.0

On is_web_request_vocabulary 0.5.0, is_web_address_vocabulary 0.2.0 and
is_outcome_vocabulary 0.2.0. Origins compare as sites: a grant to
`https://127.0.0.1` covers a hop to `https://2130706433`, and a hop whose
site no longer parses (a trailing-dot domain, an IPv6 zone, a non-decimal
port) is answered `notAWebAddress`.

- With `DRIVER_NAME=web-driver`, the service takes what the airlock
  allows the web driver from the logbook, through is_driver_unit_take_loop
  ^0.2.0 and is_airlock_api ^0.34.0, instead of serving the socket. It
  writes the run's `driver-process-serving` entry, takes each allowed
  fetch and each allowed set of web requests, and writes the outcome after
  its take. Web requests go out in order and stop at the first that
  doesn't succeed (`sendInOrder`). A reply allowed to the web driver is not
  taken yet. An earlier process's unfinished take is recorded as one that
  may have run. Set but empty or naming another driver, set with
  `INVOCATION_ID` missing or malformed, or set beside the socket's
  variables, the service exits 78. With `DRIVER_NAME` unset, it serves the
  socket as before.
- `bin/stopped.dart` is is_driver_unit_take_loop ^0.2.3's
  `driver_process_stopped` main. A unit's `ExecStopPost` runs it to write
  the run's `driver-process-stopped` entry as the driver's own user. It
  exits 0 when the entry is recorded, 1 when it isn't, and 78 when
  misconfigured.
- On is_driver_unit_take_loop ^0.2.3 and is_driver_version_check ^0.5.0,
  which move together. A driver exception's outcome now names only its
  type, not its text.
- Requests are carried out by `WebRequestSender`, shared by the socket
  and the take loop. `WebRequestDriver.maxBodyBytes` is gone; the limit
  is the sender's.
- `WebRequestSender` carries out a granted request under the sign-ins, for
  both the socket and the take loop; `WebRequestDriver` serves the socket
  with one.
- The service watches for SIGTERM and SIGINT before anything else, so a
  stop during start-up closes cleanly rather than killing the process.
- is_sign_in_vocabulary ^0.1.4, whose `decodeSignIn` no longer repeats a
  refused value. The driver never called it: a request's sign-in is parsed
  by is_web_request_vocabulary, which never repeated one either.
- Nothing the driver sends reaches an address outside the public internet
  (local networks, and the ranges no public site is reached at): not the
  request, not a sign-in's token fetch, not a redirect. `httpCall`
  resolves every name itself, connects only to an address for which
  `isNotPublicAddress` is false, and runs TLS itself against the name,
  since `dart:io` would use a connection factory's socket unencrypted.
  With no such address nothing is sent and `NotPublicAddressRefused` is
  thrown: the request answers `NothingRan`, and a redirect answers
  `RedirectNotFollowedResponse` with `notPublicAddress`. An `HttpCall`
  a deployment passes in must refuse the same way. A deployment that
  reached a service on its own network through the driver no longer can.
- A request that could not connect answers `NothingRan`, not
  `StoppedPartway`: its name didn't resolve, no address answered, or TLS
  failed or stalled past ten seconds, so not one byte of it was sent.
  `httpCall` throws `NotConnected` for these, and with
  `NotPublicAddressRefused` it is a case of the sealed `NothingSent`. A
  redirect that can't connect still stops partway, since the request
  before it was sent.
- A name with several addresses tries each 250 ms after the one before,
  and the first to connect wins, so an address that never answers can't
  use up the whole timeout.
- A site that accepts a connection and never finishes TLS no longer keeps
  it open: the driver closes it when it gives up. `httpCall` now owns each
  connection as a `RawSocket` and wraps it as a `Socket` itself, since
  `dart:io` can't close a socket mid-handshake. A site that finishes TLS
  and then stops reading an upload no longer keeps the connection either.
- A site that drops the connection during TLS is answered `NothingRan`,
  not `StoppedPartway`: no byte of the request had gone.
- `RedirectsToAnyPublicSite` follows up to five hops to any http(s) site,
  never with a sign-in.

- A request carries no headers. Its body is a `RequestBody` whose typed
  `ContentType` is the only header of the caller's that is sent, so the
  header allowlist and its checks are gone. A GET can't carry a body.
- Redirects follow the grant's `RedirectRule`: `RedirectsStayUnder` (up
  to three hops under one site's path prefix, no query, with the sign-in,
  and within the sign-in's own origins and pins), `RedirectsTo` (one hop
  to any of a set of named https sites, without the sign-in, as a
  signed download needs) or `FollowsNoRedirect`. A sign-in no longer has
  to list a site its secret is not sent to.
- An answer from a host fetched without the sign-in is read for nothing:
  no `created`, no `refusedBecause`, and its body is not logged, since its
  error can repeat the signed address it was sent.
- A redirect not followed is the response, `RedirectNotFollowedResponse`
  with the driver's reason, not `StoppedPartway`.
- Responses are `SuccessfulResponse`, `UnsuccessfulResponse` or
  `RedirectNotFollowedResponse`, with a typed status and a `created` that
  is a `CreatedId`, never empty. A status outside
  100 to 599 is `StoppedPartway`.
- `WebResponse.redirects` and every log line name sites only: a path can
  carry a token however it is encoded.
- `HttpCall` takes an `OutgoingRequest`: `OutgoingGet`, which has no body,
  or `OutgoingChange`.

## 0.16.0

- A request may carry only the header `content-type`. Any other is
  `NothingRan` before a token is fetched or anything is sent.
  A caller's `host` used to go out with the sign-in's bearer, so a shared
  front end could route the bearer to a backend that never issued it.
  `x-forwarded-host`, `forwarded` and hop-by-hop headers could do the same
  or worse. `host` now always comes from the URL. A header is refused, not
  dropped, because a request without a header it named can mean something
  else.
- A header value with a space or tab at either end is `NothingRan`. HTTP
  trims it, so the value checked would not be the value sent.
- `HttpCall` and `httpCall` take a `Method`, not a `String`, so a method
  the vocabulary doesn't name can't be sent.
- Every site a sign-in is shown to must be https; a credential file
  naming an http one fails to load. A bearer could go to an http origin in
  the clear, and through any proxy on the way.
- The driver connects directly, never through a proxy the environment
  names (`http_proxy`, `https_proxy`). dart:io's default followed them, so
  a variable in the unit's environment chose the route a secret took.
- `Credential`, `ClientCredentials` and `BearerToken` have no public
  constructors: `Credential.parse` is the only way in, so every rule it
  checks holds. Their sites and pins are unmodifiable copies. The driver
  no longer re-checks a sign-in's `authorization` value, since no
  credential can hold one that can't be sent.
- A GET with a body is `NothingRan` before a token is fetched, and
  `httpCall` never writes a GET's body. dart:io refuses one with an error
  that repeats the body, which reached the log and a kept reason, and was
  reported as `StoppedPartway` though nothing left.
- The driver's log never shows a request's query, which can hold a token:
  a request that drops or answers non-2xx is logged by site and path.
- A credential error about a pinned site names the site as parsed, not the
  file's own text for it.
- Requires is_web_address_vocabulary ^0.1.4, whose decoders no longer
  copy the text they refuse into an error, where a signed URL's token
  could reach a log, and whose `Origin.parse` refuses a port outside
  1 to 65535 rather than accepting it or throwing.
- Installs as a command: `dart pub global activate is_web_request_driver`
  puts `web_request_driver` on the PATH, which runs the service.

## 0.15.2

- Every request gets an answer, and none ends the driver. A header whose
  name is not an HTTP token, or whose value holds more than visible ASCII,
  space and tab, is `NothingRan` before anything is sent. dart:io threw on
  one as it set the header, and the uncaught error ended the process and
  every request in flight.
- A request that is not exact UTF-8 is `NothingRan`, not carried out with
  the bad bytes replaced.
- A bearer token, from its file or from a token service, must be one word
  of visible ASCII, so it can go in a header as it is. Every header sent,
  the sign-in's `authorization` among them, is checked before anything
  goes out. A token lifetime must be positive and is kept to at most a
  day, so `expires_in` can't overflow the clock.
- Only an issued token is kept. A token fetch that failed in a way nobody
  foresaw no longer stays cached, failing every later request under that
  sign-in until the driver restarted.
- Any other error while getting a token is `NothingRan`, since the request
  itself was never sent. Any other error after that is answered as
  `StoppedPartway` with nothing known done. Both are logged by type alone,
  since an error's message can hold a header's value.
- A log that throws changes no answer: a line that can't be written is
  dropped.

## 0.15.1

- is_web_request_vocabulary ^0.1.1. A request naming one header twice,
  ignoring case, is `NothingRan` before anything is sent. HTTP sends only
  one of the two, so the airlock could have checked one value while the
  other went out.

## 0.15.0

- Depends on `is_web_request_vocabulary` ^0.1.0 and `is_outcome_vocabulary`
  ^0.1.0 in place of is_effects, which is broken up into vocabularies. The
  JSON is unchanged, so this driver and an airlock on is_effects 0.15 or
  later still read each other.
- A program that names `GrantedRequest`, `WebResponse` or `Outcome`
  imports them from those vocabularies.

## 0.14.0

- is_effects ^0.17.0. Its wire format is unchanged from 0.15, so this
  driver and a 0.15 airlock still read each other.
- is_effects no longer re-exports `SignIn`, `Origin`, `WebPath` or
  `PathPrefix`, so this package depends on `is_sign_in_vocabulary` ^0.1.0
  and `is_web_address_vocabulary` ^0.1.2 directly. A program that names
  those types imports them from there.
- A redirect to a bare site is read through `WebPath.parse`, which since
  is_web_address_vocabulary 0.1.2 gives the root for an empty path.

## 0.13.0

- **Breaking:** is_effects ^0.15.0. A request that is not carried out is
  `NothingRan` or `StoppedPartway`, never `Refused`, and the answer's JSON
  kind is `nothingRan` or `stoppedPartway`. An airlock before is_effects
  0.15 can't read either, so deploy this only after the airlock moves.
- `NothingRan` when the request never left the driver: not a request, too
  large, a path off its site, a sign-in it doesn't hold or that isn't for
  the site or doesn't reach the path, or a token the sign-in service would
  not issue.
- `StoppedPartway` once the request was sent, whatever stopped it: a
  dropped connection or a timeout, a redirect it won't follow, or a body
  it can't keep. `done` is the last answer that arrived: the status and
  created id when the body couldn't be kept, the redirect when a hop was
  refused, and null when no answer arrived at all.

## 0.12.1

- is_unix_socket_user_check ^0.2.1, whose refusal reasons never contain
  a line break, so a refused caller's log line stays one line even when
  the OS error's message spans two.

## 0.12.0

- is_unix_socket_user_check ^0.2.0. A refused caller now leaves one log
  line before its socket closes, saying why: `refused a caller: not
  allowed: user 1001 is not one of {998}`, or `refused a caller: unread:
  ` and why the kernel did not say who it is, with the OS error when
  reading it failed. Still refused, still closed.
- `WebRequestDriver.start` takes a `socketUserReader`, the running
  kernel's by default. `SocketUserReader` and `Kernel` are exported.

## 0.11.2

- is_effects ^0.14.3, locked at 0.14.3, so a build of this driver
  resolves the same is_effects as the rest of the home. No change in
  behaviour.

## 0.11.1

- is_effects ^0.14.2, locked at 0.14.2, so a build of this driver
  resolves the same is_effects as the rest of the home. No change in
  behaviour.

## 0.11.0

- **Breaking:** is_effects ^0.14.0. The socket reads a `GrantedRequest`
  (`decodeGrantedRequest`), so a request must carry `grantedPathPrefix`
  covering its path, or it is refused before anything is sent. An
  airlock built before is_effects 0.14 sends none, so this driver must
  be deployed with or after an airlock that does.
- A redirect on the request's own site is checked against its grant on
  every request, since every grant now has a prefix; a grant of a whole
  site is `/`, which covers every path on it.

## 0.10.0

- **Breaking:** `WebRequestDriver` is the service, in one class:
  `WebRequestDriver.start(signIns, caller:, socket:, http:, now:, log:,
  maxBodyBytes:)` binds the socket and serves it until `close()`.
  `WebRequestDriverService` is gone, and `WebRequestDriver` no longer
  `CarriesOutWebRequests` in-process.
- **Breaking:** `package:is_web_request_driver/service.dart` is gone, with
  `WebRequestDriverSocket` and `CheckDriver`. A caller holds its own client
  over is_effects' wire codec, so nothing outside this package depends on
  its code. `UserId` comes from the main library.
- The socket's protocol, and how the driver signs, redirects and refuses,
  are unchanged.

## 0.9.0

- **Breaking:** a second kind, `bearer-token` (`BearerToken`): a token
  issued ahead of time, such as a Meta system user's, sent as
  `Authorization: Bearer` and never fetched or refreshed. A `switch` over
  `Credential` needs its case.
- `pathPrefixes`, optional on every kind: for each site it lists, the
  only path prefixes the sign-in reaches there. A request or redirect
  outside them is refused and never sent.
- A reply field path's numeric key indexes a JSON list (`messages.0.id`),
  and a whole number reads as its digits (Meta's `error.code` is 190).

## 0.8.0

- **Breaking:** is_effects ^0.13.0.
- A redirect that stays on the request's own site must stay under
  `Request.grantedPathPrefix`, when it has one. A hop that leaves it, or
  whose path `WebPath.parse` refuses (such as `%252e`, which a server could
  decode twice into `..`), is refused and not followed. The refusal names
  the site and the prefix, never the hop's path or query. A redirect to
  another site still goes only where the sign-in is for.

## 0.7.0

- The service checks its caller through is_unix_socket_user_check instead
  of its own copy of the socket's user read. A connection whose user can't
  be read is refused, as before.
- **Breaking:** `WebRequestDriverService.start` takes the caller as a
  `UserId` (exported from `service.dart`), not an `int`. `UserId.parse`
  refuses 65534, 4294967294 and 4294967295, so the service can't be
  configured to let in `nobody` or an unmapped user; the service binary
  exits 78 on one.

## 0.6.2

- A 2xx reply logs one line: `POST https://api.example as some-bot 201
  created 1`. Method, site, sign-in, status and created id; never the path
  or the body. A request sent straight to the socket, not through the
  airlock, used to leave no trace when it succeeded.

## 0.6.1

- A network failure's `Refused` reason no longer names the address it
  failed at. Dart's `HttpException` prints its uri with the query, so a
  connection dropped after a redirect put a pre-authenticated download's
  token into the reason. It now gives the site and the failure's message;
  the log gets the hop without its query. The same holds for a token
  request that fails, and for a path that would leave its origin.

## 0.6.0

- is_effects ^0.12.0. The web request wire is unchanged from 0.11.
- A `TextBody` keeps a leading byte order mark (U+FEFF), as is_effects
  0.11.1 asks. `utf8.decode` drops it, so 0.5.0 returned the text without
  it.

## 0.5.0

- is_effects ^0.11.0. A 2xx response's body comes back as `Request.keep`
  asks: `NoBody`, `TextBody` or `BytesBody`. `maxBodyBytes` (16 MiB by
  default) caps what is read; keeping a body over it is `Refused`, as is
  keeping text that isn't UTF-8.
- A GET's redirect is followed, only to a site in the sign-in's file (or,
  with no sign-in, the site decided), for at most three hops, and every hop
  is named in `WebResponse.redirects` without its query. The sign-in's
  secret goes only to the site decided, never across a hop. Any other
  redirect is `Refused`; a non-GET still gets its redirect as the answer.
- **Breaking:** `HttpCall` takes a fifth argument, the most body bytes to
  read, and `HttpResult` is `({int status, Uint8List? body, Uri? location})`:
  the body as bytes, null when over that limit.

## 0.4.2

- `httpCall` no longer follows redirects. A 3xx comes back as the response's
  status, so a request goes only to the site it was decided for, and the
  logbook shows where it went. `dart:io` followed GET and HEAD redirects, and
  a POST's 303, to any site, up to five hops, and the logbook never showed it.

## 0.4.1

- `WebRequestDriverSocket(socket, checkDriver:)`: an optional `CheckDriver`
  that runs on each connected socket before the request is written. A
  reason it returns becomes `Refused` and the driver never sees the request.
  The airlock uses it to check which release the kernel says the driver is.

## 0.4.0

- Renamed from `is_web_driver`: the package is `is_web_request_driver`, and
  `WebDriver`, `WebDriverService` and `WebDriverSocket` are
  `WebRequestDriver`, `WebRequestDriverService` and `WebRequestDriverSocket`.
  `WebDriver` is already the W3C name for browser automation. The service
  reads `WEB_REQUEST_DRIVER_SOCKET` and `WEB_REQUEST_DRIVER_CALLER` in place
  of `WEB_DRIVER_SOCKET` and `WEB_DRIVER_CALLER`.
- is_effects ^0.9.0: `carryOutWebRequest` returns `Outcome<WebResponse>`
  (formerly `WebRequestOutcome`), and the socket uses `encodeWebResponse` and
  `decodeWebResponse`. The JSON is unchanged, so a 0.3.0 driver and a 0.4.0
  airlock still understand each other.

## 0.3.0

- is_effects ^0.8.0. The API is unchanged, but it takes and returns
  is_effects types, so it can't share a project with is_effects 0.7. The
  socket's JSON is byte for byte the same, so a 0.2.0 driver and a 0.3.0
  airlock still understand each other.

## 0.2.0

- One web driver and its socket: `SigningWebDriver` is `WebDriver`, the web
  driver itself, holding the secrets; `SocketWebDriver` is `WebDriverSocket`,
  the airlock's side of the web driver's socket. The old names said there
  were two kinds of web driver.
- is_effects 0.7.0: `CarriesOutWebRequests.carryOutWebRequest` returning
  `WebRequestOutcome` (formerly `WebDriver.send` and `Sent`, retired by name), and
  `Request.path` a `WebPath`, which cannot name another site.
- The driver as its own service (`dart run is_web_driver:service`), which
  answers only the airlock's user, as the kernel reports it for the socket.
  Each driver is a wall of its own.
- `WebDriverSocket` in `package:is_web_driver/service.dart`: the airlock's
  side, which `CarriesOutWebRequests` and holds no secret.
- Why a destination refused reaches the airlock as a word, not a body, since
  the logbook keeps it for good. `WebRequestOutcome.refusedBecause` is
  the reply field the sign-in's file names in `refusedBecause`, such as
  `error.code`. A refused token's `Refused` reason carries OAuth's `error`
  code. The whole body is only logged, for whoever runs the driver
  (`WebDriver(log:)`; the service logs to stdout).
- `created` and `refusedBecause` are `ReplyField`s, paths of keys into a JSON
  reply, checked when the sign-in's file loads.
- The socket speaks is_effects' own JSON for `Request` and
  `Outcome<WebRequestOutcome>`, shared with the airlock, in place of this
  package's own codec. An answer it can't read is `Refused`, never guessed at.

## 0.1.0

- First release: `SigningWebDriver`, the `WebDriver` from `is_effects` that
  holds each sign-in's secret. It signs only for the origins a sign-in's file
  lists, refuses paths that would leave their origin, and fills
  `Sent.created` from the reply field the sign-in names.
- `Credential` and its first kind, `ClientCredentials` (OAuth 2), loaded one
  file per sign-in from systemd's `$CREDENTIALS_DIRECTORY`.
