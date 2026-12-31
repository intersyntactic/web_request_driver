# is_web_request_driver

intersyntactic's web request driver: the service behind the flight director's
`CarriesOutWebRequests` (from
[is_web_request_vocabulary](https://pub.dev/packages/is_web_request_vocabulary)), making each
`GrantedRequest` under one of its named accounts, each an identity of its own.
A tool describes the request and names an account, and the flight director decides on
it. The web request driver holds the secret and is the only piece that ever
sees it.

It knows nothing about any destination. An account's kind is a way of
proving who you are, such as OAuth 2 client credentials. Everything a
destination adds sits in that account's file: where its token comes from,
which sites it's for, and which field of a response names what was made. So
Teams, Slack or GitHub is a file, not a change to this package.

## Install

With the Dart SDK:

```
dart pub global activate is_web_request_driver
```

That puts `web_request_driver` on your PATH. It runs the service, which
reads `WEB_REQUEST_DRIVER_SOCKET`, `WEB_REQUEST_DRIVER_CALLER` and
`CREDENTIALS_DIRECTORY` and exits 78 when one is missing; see
[Running as its own service](#running-as-its-own-service).

## What carrying out a web request does

1. **The path stays on its origin.** `path` is appended to `origin`, and the
   driver refuses anything that would name another site. For example,
   `@evil.example` after `https://a.example` reads as a login to
   `evil.example`.
2. **An account goes only to its own sites.** The flight director decides by name
   alone, so it can't know that an account next to an origin outside its file
   would hand a token to a stranger. Only the driver can, and it refuses that
   web request.
3. **Nothing reaches an address outside the public internet.** The
   flight director approves a name, not where it resolves, and a public name can
   resolve to a router's admin page, a tailnet host or a cloud's metadata
   address, or to a range no public site is reached at. So for every
   connection (the request, an account's token fetch, each redirect) the
   driver resolves the name itself, connects only to an address for which
   `isNotPublicAddress` is false, and runs TLS against the name, not the
   address. When there is none, nothing is sent: the request answers
   `NothingRan`, a token fetch makes it `NothingRan` too, and a redirect is
   answered `notPublicAddress`. A name with several addresses tries
   each 250 ms after the one before, and the first to connect wins. When
   the request itself can't connect within ten seconds (the name doesn't
   resolve, no address answers, or TLS fails or stalls), nothing of it was
   sent either, so it answers `NothingRan`, which the flight director may try
   again. A redirect that can't connect stops partway instead, since the
   request before it was sent.
4. **The driver signs the request.** It does this the way the account's kind
   says, and keeps any token until five minutes before it expires. Concurrent
   web requests share a single fetch.
5. **It reads what the destination made.** That becomes
   `SuccessfulResponse.created`: the field the account names, taken from a
   2xx JSON response.

6. **It says why a destination refused.** A failure moves a piece of
   information of its own: why. A `400`'s body names the problem, and a
   refused token's names the cause (`AADSTS7000215` is a wrong secret).
   The logbook keeps what it's given for good, so it gets **a word, not the
   body**. `UnsuccessfulResponse.refusedBecause` is the one field the account
   names as its reason, such as `error.code` → `ConversationNotFound`. A
   refused token's `NothingRan` reason carries OAuth's own `error` code, such
   as `invalid_client`. A GET's or a
   token's whole body goes only to the driver's log, for whoever runs it.
   The body answering a request that changes something is never logged,
   since a site can repeat what it was sent and an approval card's buttons
   carry secrets: the log gets the reason alone, when it is a code word of
   at most 48 characters. The service logs to stdout, which is the journal
   on the box, and bodies are clipped to 2,000 characters. Every log line names a
   site, never a path or query: a path holds conversation ids, and either
   can carry a token however it is encoded. A successful response gets one
   line: method, site, account, status and created id. A token service's
   200 is never logged, since that body is the token.
7. **It keeps a body only when asked.** `ProposedRequest.keep` says `none`, `text`
   or `bytes`, and only a 2xx body is kept. A body over `maxBodyBytes`
   (16 MiB unless the program sets it) is never read past the limit, and
   asking to keep one is `StoppedPartway`, as is asking for text that isn't
   UTF-8.
8. **It follows a redirect only as the grant says.** The flight director grants each
   request a `RedirectRule`, and the driver follows a hop only when
   `RedirectRule.decide` says to. Only a GET's redirect is ever followed,
   since a GET changes nothing.
   - `RedirectsStayUnder` follows up to three hops that stay under one
     site's path prefix, each with no query, carrying the account. Such a
     hop must also stay where the account reaches: one of its `origins`,
     and under its `pathPrefixes` there.
   - `RedirectsTo` follows exactly one hop, to one of a set of named
     https sites (such as a team site and a OneDrive), with
     no account. That is a signed download address, such as Microsoft
     Graph's file content, whose query carries its own permission. The
     account need not list that site, since its secret never goes there.
   - `RedirectsToAnyPublicSite` follows up to five hops to any http or
     https site at a public address, never with an account, for a
     grant to any address. A remote site picks each hop, and like every
     connection (step 3) a hop never reaches an address that isn't public: it is
     answered `notPublicAddress` before any byte is sent.
   - `FollowsNoRedirect` follows none.

   Every hop followed is in `WebResponse.redirects` as its site alone. A
   redirect it does not follow is the response: a
   `RedirectNotFollowedResponse` with the status and why (`otherOrigin`,
   `outsidePrefix`, `outsideAccountPins`, `tooManyRedirects` and so on), and
   nothing is sent to where it pointed.

`Ran(WebResponse)` means the request left the home and got a response, whatever
its status: a `SuccessfulResponse` for a 2xx, an `UnsuccessfulResponse` for
a 1xx, 4xx or 5xx, or a `RedirectNotFollowedResponse`. Anything else splits
on whether the request was sent:

- `NothingRan` means it never left the driver: an unknown account, a
  foreign origin or path, or a token the account service wouldn't issue.
  It is safe to retry.
- `StoppedPartway` means it was sent and stopped before a response could be
  kept: the connection dropped or timed out, or the body couldn't be kept
  as asked. It is never safe to retry, since a POST may already have done
  its work. `done` is the 2xx that arrived, without its body, when the body
  was what couldn't be kept; otherwise null. A hop that drops after a
  redirect was followed has no `done` either: only a GET follows, so
  nothing was changed.

A reason can leave the machine, shown to the person who asked, so
it names a site but never an address's query or anything the site sent: a
network failure gives its site and what failed (`Connection closed before
full header was received`), not the address it failed at.

## Files

The driver makes web requests and runs no program on a body. Reading a
fetched document, or building one to send, is a program the program driver
runs on a file; the web driver only moves the bytes between the web and two
folders per suit, which infra makes and removes with the suit's programs:

- `/run/is-<agency>-fetched/<suit>/`, which this driver writes and the
  program driver reads.
- `/run/is-<agency>-built/<suit>/`, which the program driver writes and
  this driver reads.

The suit is the one the grant names (`GrantedFileSave.suit`,
`GrantedFileSend.suit`), which the flight director takes from the
trajectory's assignment, so one trajectory's request never touches
another's files. The driver never makes or removes a folder: a missing one
is a refusal. Infra's agency folders are root's and 0711, so the driver
opens one only to pass through to the suit's folder inside, never to read
it. `dart run tool/test_on_box_layout.dart` tests that layout as the
driver's own user.

When a trajectory closes, its suit is stopped, which removes its folders,
and the suit's number can go to the next trajectory within seconds, whose
start makes new folders under the same paths. So the folders a request
uses are held open before the driver takes it from the logbook, and its
files are reached only through them, never by path.
The logbook refuses a take once the allow's trajectory has closed, and a
closed trajectory stays closed, so a take that lands shows the folders
held are that trajectory's own. A folder that can't be held is a refusal:
the take is written, its outcome `NothingRan`, and nothing is sent. A
request carried out over the socket, which has no take, holds its folders
from before anything is sent.

### Saving a fetched body

A grant to save a body to a file (`GrantedRequest.savingToFile`) fetches
like any GET, then writes a 2xx body to `<sha256>` in the suit's fetched
folder held for it: to a new temporary file first, synced, made 0440, then renamed, so
a file under a sha256 name is always whole. The response names the file by
its sha256, size and media type (`savedFile`: `type/subtype` only, never the
site's parameters), never the bytes or where they are. A body over the
grant's cap or the driver's own, or one that would take the suit's fetched
files past 256 MiB, is not saved, and the outcome is `StoppedPartway`: the
fetch was done. Saves for one suit run one at a time, so concurrent saves
can't all pass the limit. When the suit stops mid-fetch and a new folder is
made under the same path for its next trajectory, the save fails
(`StoppedPartway`) and the new folder stays empty.

### Sending a built file

A request whose body is a `BuiltFile` reads `<sha256>` from the suit's
built folder held for it, under a grant to send it
(`GrantedRequest.sendingBuiltFile`).
The file is opened inside the folder without following a link, then read
whole, and refused when it is a link or a folder, is over the grant's cap,
or doesn't hash to its name, and only then sent: the bytes
sent are the bytes checked, never the file read again. Each refusal is
`NothingRan`, before a byte leaves.

## Accounts

`Credential.load(directory)` reads every file in `directory`, one per
account, each named for its account. That is the layout systemd's
`LoadCredential=` produces in `$CREDENTIALS_DIRECTORY`, where only the
service's user can read the files. The program that runs the driver passes
in that directory. This package never reads the environment.

| kind | signs with | fields |
|---|---|---|
| `client-credentials` | an OAuth 2 bearer token from `tokenUrl` (https only) | `tokenUrl`, `clientId`, `secret`, optional `scope` |
| `bearer-token` | the bearer token it holds, issued ahead of time and never refreshed | `token` |

Every kind also takes `origins`, the only sites the account is ever shown
to, each https, since the secret travels there. A `Credential` comes only
from its file, through `Credential.parse`, and its sites and pins can't
be changed once read. The driver connects to every site directly, never
through a proxy that `http_proxy` or `https_proxy` names; a deployment
that needs a proxy passes its own `HttpCall`, which must still refuse an
address that isn't public (a proxy resolves names itself, so it has to
do the check). Every kind also takes two optional response fields, each a
path of keys such as `error.code` or `messages.0.id` (a number indexes a list): `created`, naming what a 2xx
response made, and `refusedBecause`, naming why a non-2xx response refused. Either
reads text, or a whole number as its digits, from a body of at most 64 KiB
that checked_json reads: a longer body, or one with a key twice or a number
from 2^53 up anywhere in it, gives neither.

A kind may also take `pathPrefixes`, an object from some of its `origins`
to the path prefixes it reaches there. A request, and every redirect that
carries the account, to a site listed there must be under one of them; a
site not listed is bounded only by `origins`. A prefix ends in `/` and covers only longer paths. This
bounds a broad token in the one place that holds it, whatever the request
was granted.

For example, a Meta system user's token could send from every number on the
business account, so its file pins it to one:

```json
{
  "kind": "bearer-token",
  "token": "<system user access token>",
  "origins": ["https://graph.facebook.com"],
  "pathPrefixes": {"https://graph.facebook.com": ["/v27.0/<phone number id>/"]},
  "created": "messages.0.id",
  "refusedBecause": "error.code"
}
```

For example, a Teams bot's `created` is the new activity's
id, which a card press names later. Its `refusedBecause` is the Bot
Framework error's code:

```json
{
  "kind": "client-credentials",
  "tokenUrl": "https://login.microsoftonline.com/<tenant>/oauth2/v2.0/token",
  "clientId": "<app id>",
  "secret": "<app secret>",
  "scope": "https://api.botframework.com/.default",
  "origins": ["https://smba.trafficmanager.net"],
  "created": "id",
  "refusedBecause": "error.code"
}
```

## Running as its own service

Each driver is a wall of its own
([RULINGS](https://github.com/enspyrco/intersyntactic/blob/main/RULINGS.md)).
It runs as its own OS user, holds only its own secrets, and answers only
the flight director's user. So the driver runs as a service:

```
WEB_REQUEST_DRIVER_SOCKET=/run/intersyntactic-web-driver/web-driver.sock \
  WEB_REQUEST_DRIVER_CALLER=<the flight director's user> \
  dart run is_web_request_driver:service      # CREDENTIALS_DIRECTORY from LoadCredential=
```

The service reads who is calling from the socket, as the kernel reports it
(`SO_PEERCRED`), through is_unix_socket_user_check, which every
intersyntactic service shares. It answers no one else: a connection from
any other user, or one whose user the kernel can't name, is closed
unanswered, and no web request is made. The caller is a `UserId`, which
can't be `nobody` or the overflow uid 65534, so the service won't start
configured for one. A caller writes one request per connection and closes
its side. The service answers one line and closes. Both are the vocabularies' own JSON
(`encodeGrantedRequest`, `Outcome.toJson` with `encodeWebResponse`), shared
with the flight director, so neither side keeps a codec of its own. A request
with no `redirects` rule, or one whose rule doesn't cover it, is
`nothingRan`:

```
→ {"origin":"https://…","method":"post","path":"/…","account":"…","body":{"text":"…","contentType":"application/json"},"redirects":{"rule":"none"}}
← {"kind":"ran","output":{"outcome":"successful","status":201,"created":"…"}}
← {"kind":"ran","output":{"outcome":"redirectNotFollowed","status":302,"notFollowed":{"why":"otherOrigin","to":"https://…"}}}
← {"kind":"nothingRan","why":"…"}
← {"kind":"stoppedPartway","why":"…"}
```

A request carries no headers of its own. It sends its body's
`contentType` as `content-type`, `host` comes from the URL and
`authorization` from the account, so a request can't name the backend a
shared front end sends it to while it carries a bearer. A GET can't carry
a body.

A web request that got a 4xx response still `ran`. A path that would name
another site can't be built as a `WebPath`, and the socket refuses one
arriving as text before anything is made. `WebRequestDriver.start` is
the service: it binds the socket and serves it until `close`. The flight director
holds its own client of the socket, written over the same vocabularies,
so it depends on nothing in this package. Each
account is its own file, so an account that needs a wall of its own can run
as a second instance of this service with only that file.

## Taking from the logbook

When `DRIVER_NAME` is set, the service serves no socket. It runs as the
one unit of the driver it names, which must be `web-driver`, and takes
what the flight director allows that driver from the logbook:

```
DRIVER_NAME=web-driver \
  LOGBOOK_READ_SOCKET=/run/intersyntactic-logbook-read/logbook.sock \
  LOGBOOK_WRITE_SOCKET=/run/intersyntactic-logbook/logbook.sock \
  dart run is_web_request_driver:service      # INVOCATION_ID and CREDENTIALS_DIRECTORY from systemd
```

Only an unset `DRIVER_NAME` serves the socket. Set but empty or naming
another driver, set with `INVOCATION_ID` missing or not a run id, or set
beside `WEB_REQUEST_DRIVER_SOCKET` or `WEB_REQUEST_DRIVER_CALLER`, the
service exits 78 and never falls back to the socket.

It writes a `driver-process-serving` entry for the run, then, through
is_driver_unit_take_loop, takes each allow addressed to `web-driver` and
writes its outcome after the take. A fetch is one GET. Web requests go out
in order and stop at the first that doesn't succeed: nothing ran when the
first sent nothing, and otherwise the outcome stops partway with every
response so far. Each request is the one the decision holds, bound to its
granted redirect rule, never the proposal's.

A post to the trajectory's own conversation is taken the same way, under
a web address such as Teams' or with a pinned body such as Slack's: each
message the grant holds is posted in order as the account it was granted
as, and each response is read by the reading rule the grant carries, which
the flight director recorded with it. The post stops at the first message
that rule doesn't read as posted, and its outcome is the rule's reading:
which messages posted, which were refused, and which may have.

A notice that something was refused, whose every word is the flight
director's, is taken and posted as a post is. No action was proposed for it,
so its outcome names the entry that asked for the notice.

Text from a site that JSON can't hold (a lone surrogate, written as a JSON
escape, or a noncharacter) is kept with U+FFFD in its place, in a text
body, the fields kept from a JSON body, a created id and a refusal's
reason, so its outcome can always be recorded. Bytes are kept as they
came. An outcome that still can't be written is recorded as stopped
partway, saying so.

An earlier process's take left without an outcome is
recorded as one that may have run: a GET is not assumed safe to send twice.
On SIGTERM it waits for the requests already going out and their outcomes.
