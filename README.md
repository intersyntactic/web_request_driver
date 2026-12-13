# is_web_request_driver

intersyntactic's web request driver: the service behind the airlock's
`CarriesOutWebRequests` (from
[is_web_request_vocabulary](https://pub.dev/packages/is_web_request_vocabulary)), making each
`GrantedRequest` under one of its named sign-ins, each an identity of its own.
A tool describes the request and names a sign-in, and the airlock decides on
it. The web request driver holds the secret and is the only piece that ever
sees it.

It knows nothing about any destination. A sign-in's kind is a way of
proving who you are, such as OAuth 2 client credentials. Everything a
destination adds sits in that sign-in's file: where its token comes from,
which sites it's for, and which field of a reply names what was made. So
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
2. **A sign-in goes only to its own sites.** The airlock decides by name
   alone, so it can't know that a sign-in next to an origin outside its file
   would hand a token to a stranger. Only the driver can, and it refuses that
   web request.
3. **Nothing reaches an address outside the public internet.** The
   airlock approves a name, not where it resolves, and a public name can
   resolve to a router's admin page, a tailnet host or a cloud's metadata
   address, or to a range no public site is reached at. So for every
   connection (the request, a sign-in's token fetch, each redirect) the
   driver resolves the name itself, connects only to an address for which
   `isNotPublicAddress` is false, and runs TLS against the name, not the
   address. When there is none, nothing is sent: the request answers
   `NothingRan`, a token fetch makes it `NothingRan` too, and a redirect is
   answered `notPublicAddress`. A name with several addresses tries
   each 250 ms after the one before, and the first to connect wins. When
   the request itself can't connect within ten seconds (the name doesn't
   resolve, no address answers, or TLS fails or stalls), nothing of it was
   sent either, so it answers `NothingRan`, which the airlock may try
   again. A redirect that can't connect stops partway instead, since the
   request before it was sent.
4. **The driver signs the request.** It does this the way the sign-in's kind
   says, and keeps any token until five minutes before it expires. Concurrent
   web requests share a single fetch.
5. **It reads what the destination made.** That becomes
   `SuccessfulResponse.created`: the field the sign-in names, taken from a
   2xx JSON reply.

6. **It says why a destination refused.** A failure moves a piece of
   information of its own: why. A `400`'s body names the problem, and a
   refused token's names the cause (`AADSTS7000215` is a wrong secret).
   The logbook keeps what it's given for good, so it gets **a word, not the
   body**. `UnsuccessfulResponse.refusedBecause` is the one field the sign-in
   names as its reason, such as `error.code` → `ConversationNotFound`. A
   refused token's `NothingRan` reason carries OAuth's own `error` code, such
   as `invalid_client`. The whole body goes only to the driver's log, for
   whoever runs it. The service logs to stdout, which is the journal on the
   box, and bodies are clipped to 2,000 characters. Every log line names a
   site, never a path or query: a path holds conversation ids, and either
   can carry a token however it is encoded. A successful reply gets one
   line: method, site, sign-in, status and created id. A token service's
   200 is never logged, since that body is the token.
7. **It keeps a body only when asked.** `ProposedRequest.keep` says `none`, `text`
   or `bytes`, and only a 2xx body is kept. A body over `maxBodyBytes`
   (16 MiB unless the program sets it) is never read past the limit, and
   asking to keep one is `StoppedPartway`, as is asking for text that isn't
   UTF-8.
8. **It follows a redirect only as the grant says.** The airlock grants each
   request a `RedirectRule`, and the driver follows a hop only when
   `RedirectRule.decide` says to. Only a GET's redirect is ever followed,
   since a GET changes nothing.
   - `RedirectsStayUnder` follows up to three hops that stay under one
     site's path prefix, each with no query, carrying the sign-in. Such a
     hop must also stay where the sign-in reaches: one of its `origins`,
     and under its `pathPrefixes` there.
   - `RedirectsTo` follows exactly one hop, to one of a set of named
     https sites (such as a team site and a OneDrive), with
     no sign-in. That is a signed download address, such as Microsoft
     Graph's file content, whose query carries its own permission. The
     sign-in need not list that site, since its secret never goes there.
   - `RedirectsToAnyPublicSite` follows up to five hops to any http or
     https site at a public address, never with a sign-in, for a
     grant to any address. A remote site picks each hop, and like every
     connection (step 3) a hop never reaches an address that isn't public: it is
     answered `notPublicAddress` before any byte is sent.
   - `FollowsNoRedirect` follows none.

   Every hop followed is in `WebResponse.redirects` as its site alone. A
   redirect it does not follow is the response: a
   `RedirectNotFollowedResponse` with the status and why (`otherOrigin`,
   `outsidePrefix`, `outsideSignInPins`, `tooManyRedirects` and so on), and
   nothing is sent to where it pointed.

`Ran(WebResponse)` means the request left the home and got a reply, whatever
its status: a `SuccessfulResponse` for a 2xx, an `UnsuccessfulResponse` for
a 1xx, 4xx or 5xx, or a `RedirectNotFollowedResponse`. Anything else splits
on whether the request was sent:

- `NothingRan` means it never left the driver: an unknown sign-in, a
  foreign origin or path, or a token the sign-in service wouldn't issue.
  It is safe to retry.
- `StoppedPartway` means it was sent and stopped before a reply could be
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

## Sign-ins

`Credential.load(directory)` reads every file in `directory`, one per
sign-in, each named for its sign-in. That is the layout systemd's
`LoadCredential=` produces in `$CREDENTIALS_DIRECTORY`, where only the
service's user can read the files. The program that runs the driver passes
in that directory. This package never reads the environment.

| kind | signs with | fields |
|---|---|---|
| `client-credentials` | an OAuth 2 bearer token from `tokenUrl` (https only) | `tokenUrl`, `clientId`, `secret`, optional `scope` |
| `bearer-token` | the bearer token it holds, issued ahead of time and never refreshed | `token` |

Every kind also takes `origins`, the only sites the sign-in is ever shown
to, each https, since the secret travels there. A `Credential` comes only
from its file, through `Credential.parse`, and its sites and pins can't
be changed once read. The driver connects to every site directly, never
through a proxy that `http_proxy` or `https_proxy` names; a deployment
that needs a proxy passes its own `HttpCall`, which must still refuse an
address that isn't public (a proxy resolves names itself, so it has to
do the check). Every kind also takes two optional reply fields, each a
path of keys such as `error.code` or `messages.0.id` (a number indexes a list): `created`, naming what a 2xx
reply made, and `refusedBecause`, naming why a non-2xx reply refused. Either
reads text, or a whole number as its digits.

A kind may also take `pathPrefixes`, an object from some of its `origins`
to the path prefixes it reaches there. A request, and every redirect that
carries the sign-in, to a site listed there must be under one of them; a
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
the airlock's user. So the driver runs as a service:

```
WEB_REQUEST_DRIVER_SOCKET=/run/intersyntactic-web-driver/web-driver.sock \
  WEB_REQUEST_DRIVER_CALLER=<the airlock's user> \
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
with the airlock, so neither side keeps a codec of its own. A request
with no `redirects` rule, or one whose rule doesn't cover it, is
`nothingRan`:

```
→ {"origin":"https://…","method":"post","path":"/…","signIn":"…","body":{"text":"…","contentType":"application/json"},"redirects":{"rule":"none"}}
← {"kind":"ran","output":{"outcome":"successful","status":201,"created":"…"}}
← {"kind":"ran","output":{"outcome":"redirectNotFollowed","status":302,"notFollowed":{"why":"otherOrigin","to":"https://…"}}}
← {"kind":"nothingRan","why":"…"}
← {"kind":"stoppedPartway","why":"…"}
```

A request carries no headers of its own. It sends its body's
`contentType` as `content-type`, `host` comes from the URL and
`authorization` from the sign-in, so a request can't name the backend a
shared front end sends it to while it carries a bearer. A GET can't carry
a body.

A web request that got a 4xx reply still `ran`. A path that would name
another site can't be built as a `WebPath`, and the socket refuses one
arriving as text before anything is made. `WebRequestDriver.start` is
the service: it binds the socket and serves it until `close`. The airlock
holds its own client of the socket, written over the same vocabularies,
so it depends on nothing in this package. Each
sign-in is its own file, so a sign-in that needs a wall of its own can run
as a second instance of this service with only that file.

## Taking from the logbook

When `DRIVER_NAME` is set, the service serves no socket. It runs as the
one unit of the driver it names, which must be `web-driver`, and takes
what the airlock allows that driver from the logbook:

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

A reply under its conversation's web address, such as Teams', is taken
the same way: each message the grant holds is posted in order as its
sign-in, and read back as the message it posted by the id that sign-in's
`created` field reads from a 2xx. So a sign-in that replies must name
`created` (`id` for Teams' Bot Connector). The reply stops at the first
message not known to have posted. Nothing ran only while none has posted
and the stop says nothing did: nothing was sent, or a 4xx refused it. A
5xx, a redirect not followed, a request that went out unanswered, or a 2xx
with no id may have posted, so the outcome stops partway, listing only
the messages known to have posted. A 2xx with an id whose body then
didn't read is named in the outcome's reason, never counted as posted.
A reply is taken only as a sign-in that names `created`: naming it says
that sign-in's service answers by this rule, so a reply as any other
sign-in is refused before anything is sent, and never posts a first
message it can't read back. A reply with a pinned body, such as Slack's,
is not taken either: Slack answers 200 with `"ok": false` both for a
refused message and, with `internal_error`, for one that may have posted,
and no field read can tell them apart. The airlock ends each at its
valid-until.

An earlier process's take left without an outcome is
recorded as one that may have run: a GET is not assumed safe to send twice.
On SIGTERM it waits for the requests already going out and their outcomes.
