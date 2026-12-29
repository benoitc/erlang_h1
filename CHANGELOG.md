# Changelog

All notable changes to this project are documented here. Format loosely
follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions
follow [Semantic Versioning](https://semver.org/).

## [0.16.1] - 2026-12-29

### Added

- `h1:start_server/2,3` accepts `buffer` to set how many bytes one socket
  read can return, over TCP and TLS.

### Changed

- Large uploads over TCP are faster: the server now reads up to 64 KiB at a
  time instead of about 9 KiB, so handlers receive fewer, larger chunks.
  With `flow_control => manual`, the server can read up to 64 KiB past
  `recv_window`, or up to `recv_window` more when it is smaller than that.
  TLS servers keep the previous read size unless you set `buffer`, because a
  larger one makes each stalled upload hold much more memory.

## [0.16.0] - 2026-12-29

### Added

- Server handlers can now take a sixth argument carrying the connection's
  cached peer address and peer certificate, avoiding per-request lookups
  for embedders that inspect them on every request. Existing five-arity
  handlers work unchanged.
- `h1:start_server/2,3` and `h1:serve_socket/2` accept `handler_mode =>
  inline` (default `spawn`) to run handlers inside the connection process
  instead of spawning an intermediate process per request, either handling
  the request directly or delegating stream events to a caller-spawned
  worker.

### Changed

- Reduced per-request allocations, redundant header scans, timer churn,
  socket option calls, and per-request process messaging on the HTTP/1.1
  server path while preserving pipelining order, flow control, and parser
  limits.

### Fixed

- A valid request whose headers fit within `max_header_block_size` could
  be rejected with 431 when its body or a following pipelined request
  arrived in the same socket read, or when a folded header or trailer
  line (`obs-fold`) was split across socket reads. Only original header
  and trailer bytes now count toward `max_header_block_size`, each once,
  independent of socket segmentation.
- Requests rejected for conflicting `Content-Length` values,
  `Transfer-Encoding` on HTTP/1.0, or forbidden trailer fields now receive
  a `400 Bad Request` response before the connection closes instead of an
  abrupt close with no response.

## [0.15.1] - 2026-12-29

### Fixed

- A client connecting over TLS to an IP address written as a string,
  such as `"127.0.0.1"`, sent that address as the TLS server name (SNI),
  which the TLS specification forbids. It now sends no server name. The
  server's certificate is still checked against the IP address. An IPv6
  address such as `"::1"` could not be connected to at all, over TCP or
  TLS; it now connects, and the default `Host` header puts it in
  brackets.
- The `Host` header a client adds by default left out the port, so a
  connection to port 8080 sent only the host name. A server or proxy that
  picks the site from `Host` could then answer for the wrong one. The
  header now carries the port unless it is the default one, 80 over TCP
  or 443 over TLS.

## [0.15.0] - 2026-12-13

### Added

- `h1:connection_info/1` tells you what a connection runs over: TCP or
  TLS, and over TLS the TLS version, the negotiated ALPN protocol and the
  server name (SNI) the client sent. Use it, for example, to answer 421
  Misdirected Request when a request's `Host` differs from the name the
  client asked for in the TLS handshake. It returns the same keys as
  `h2:connection_info/1`, so code can treat both protocols alike.

## [0.14.0] - 2026-11-30

### Fixed

- A server closing a client connection killed the process that had
  opened it, although that process already had its response. Any normal
  close by the server did it: a response with `Connection: close`, an
  idle close, a keep-alive limit. A process that trapped exits got an
  exit message on top of the `{closed, Reason}` event, and after
  `h1:controlling_process/2` the process that had opened the connection
  could still die with it, or stop it by exiting. A client connection is
  no longer linked to the process that opens it: it watches its owner,
  stops with `{shutdown, owner_down}` when the owner exits, and reports
  every close with `{closed, Reason}`.
- A client connection crashed when a server answered 101 Switching
  Protocols to a request not sent with `h1:upgrade/3,4`. It now closes
  with the reason `unexpected_upgrade`, and the bytes the server sent
  after the 101 are never read as HTTP/1.1.

### Changed

- If your code relied on dying together with its client connection, it
  no longer does: watch for the `{closed, Reason}` event, or monitor the
  connection.

## [0.13.1] - 2026-11-21

### Fixed

- A server kept the connection open after a handler refused a CONNECT.
  Bytes the client had sent right after the CONNECT, meant for the tunnel,
  were then read as new requests, so a client could slip requests to the
  proxy itself. As RFC 9931 requires, a CONNECT answered with anything
  other than `h1:accept_connect/3,4` is now the last response on its
  connection: it says `Connection: close` and nothing after it is read as
  a request.
- A client upgrade (`h1:upgrade/3,4`) never returned when the server
  refused it with a status other than 101. If the server then closed the
  connection, as a proxy refusing a tunnel does, the caller failed with a
  bare "peer closed"; if the server kept the connection open, the caller
  waited for its timeout. The upgrade now returns an `http_status` error
  with the status and headers as soon as the refusal arrives, so you can
  tell, for example, that a proxy answered 403 or 502. The refusal is still
  delivered as a normal response.

## [0.13.0] - 2026-11-20

### Added

- `h1:internal_error/2` answers a request whose handler failed: a 500
  when no response was started, or a cancel when one was, so the client
  never sees a half-written response completed with error text. Custom
  server loops, such as one under Ranch, can now share the fallback h1
  uses itself.
- A new page, `docs/closing.md`, explains when and how a connection closes
  and what each close reports.

### Changed

- A server connection that closes in stages now reports why it closed (for
  example after an early response, or after the last response) rather than
  how the drain ended (timeout, budget spent, or the client closing). A
  cancel already worked this way.

### Fixed

- A client could make a server read and queue any number of pipelined
  requests while the first one was still being answered, growing the
  server's memory without bound: 2.8 MB of small pipelined requests made
  one connection hold about 88 MB. The server now reads the next pipelined
  request only once the current response has ended, so TCP holds such a
  client back and a connection holds at most one read of input ahead.
- Responses to pipelined requests could be written into each other when a
  handler returned before its response had ended, for example by handing
  the rest of the response to another process. Pipelined requests are now
  served one at a time, as Cowboy does, so responses always go out in
  request order. Code that drives a connection directly now receives the
  next pipelined request only after answering the current one.
- Bytes a client sent right after a CONNECT request, before the handler
  accepted it, were read as HTTP and answered with 400 when they looked
  like a line. They are now held and returned with the socket, as the start
  of the tunnel.
- After a cancel, a pipelined request read behind the point where the
  server connection closes could still have its handler run, when the
  handler before it returned while its response was still being sent. That
  handler's response was then written into the middle of the earlier one.
  Handlers now run only for requests that will be answered.
- A client that cancelled two pipelined requests could still receive the
  response to the first of them after its reset. The connection now closes
  at the earliest cancelled request, whatever the order of the cancels.
- On a server, cancelling a pipelined request that waited behind another
  one dropped its response but still ran its handler, so the handler's side
  effects happened anyway. That handler no longer runs.
- A client could still start an upgrade while closing for a cancelled
  request, which corrupted the response being read. The upgrade is now
  refused, as a new request already was.
- A handler that crashed after starting its response had the error text
  written into that response, which then ended as if it had succeeded. The
  response is now cut short, so the client knows it is incomplete. A crash
  before any response still answers 500.
- A server cancel while the request body was still arriving closed the
  connection outright, and the client could lose the response bytes already
  sent to a connection reset. The connection now stops sending, drains the
  incoming body within the early response drain budget, then closes. Send
  calls on the cancelled stream return an error during that drain instead
  of exiting.
- A client that called upgrade while responses to earlier requests were
  still arriving corrupted those responses, and a request sent while an
  upgrade waited for its answer went out on a connection about to switch
  protocols. An upgrade now needs an idle connection and is refused
  otherwise, and requests are refused while an upgrade is waiting.
- The documentation said a second response on a stream is refused with
  `response_already_sent`. That holds while the first response is in
  progress; once it has ended the call returns `unknown_stream`.

## [0.12.0] - 2026-11-20

### Fixed

- A server handler that cancelled a response it had started left the
  connection open with an unfinished response on it, so the client waited
  for the rest of the body until a timeout. HTTP/1.1 can only signal an
  abandoned response by closing, so cancelling a stream whose response has
  not ended now closes the connection: the client reads what was sent, then
  end of file, and knows the response is incomplete. The same applies when
  no response byte was sent yet. Pipelined requests waiting behind the
  cancelled one are dropped with the connection. The handler is notified as
  before.
- A client that cancelled a request kept the connection open: the response
  to the cancelled request was still delivered, and a server waiting for
  the rest of a request body kept waiting. Cancelling a request whose
  response has not ended now closes the connection, after the responses to
  earlier pipelined requests have been delivered. The connection stops
  normally, as it does after `h1:close/1`.
- A handler on a server started with `h1:start_server/2,3` was usually not
  told when its client disconnected in the middle of a request. It now
  receives the stream reset, as handlers under `h1:serve_socket/2` already
  did.
- After a cancel, later send calls on the stream could still write to the
  socket. Nothing is written once a stream is cancelled.
- Sending a second final response on a stream wrote a second status line
  into the body of the first. It is now refused with
  `response_already_sent`. Interim (1xx) responses before the final one
  still work.

## [0.11.1] - 2026-11-19

### Fixed

- A server treated an `Upgrade` header on an HTTP/1.0 request as an upgrade
  request, so a handler could switch protocols with a client or an old proxy
  that has no upgrade mechanism. HTTP/1.0 requests are now handled as plain
  requests: the `Upgrade` header is ignored and no longer shown to the
  handler, and `h1:accept_upgrade/3` refuses them. HTTP/1.1 upgrades are
  unchanged.

### Added

- `h1:request_version/2` tells a handler which HTTP version a request
  arrived with, so it can, for example, refuse HTTP/1.0 requests on a path
  that only serves upgrades.

## [0.11.0] - 2026-11-13

### Added

- A server handler that read its request body slowly could not slow the
  client down: the server read the socket as fast as the client sent and
  queued the whole body in memory. Start the server with
  `flow_control => manual` and the server stops reading once `recv_window`
  bytes (64 KiB by default) wait unread, then resumes as the handler gives
  them back with the new `h1:consume/3`, as with h2 and quic_h3. TCP then
  holds the client back. Responding early, a handler that exits, and the
  request timeouts still end a paused request. The default, `auto`, behaves
  as before.
- The client gets the same control over response bodies. A request sent with
  `flow_control => manual` (or every request, when the connection is opened
  with it) stops reading once `recv_window` bytes of the response wait
  unread, so a client that reads slowly now holds the server back instead of
  buffering the whole response. A stream handler that exits releases the
  window.

## [0.10.1] - 2026-11-11

### Fixed

- A server response with no body (a 204, a 304, a 1xx, or any answer to a
  HEAD request) could be sent with chunked framing and a stray end-of-body
  marker. On a kept-alive connection the client then read those bytes as the
  start of the next response and failed it; browsers reported an invalid
  response, for example on the request after a CORS preflight. These
  responses now end at their headers, a 204 or 1xx no longer carries a
  `Content-Length`, and any body or trailers you send for them are dropped.
  Answering HEAD with the body you would send for GET now gives the right
  `Content-Length` and no body.
- A handler that answered with `Connection: close` did not close the
  connection. The client stopped using it, but the server kept the socket
  open until the idle timeout. The server now closes the connection after
  that response.
- A client that pipelined several requests and marked a later one with
  `Connection: close` lost that request. The server closed the connection
  after the response it was sending at the time, so the request asking to
  close was never answered. The server now answers every request up to and
  including that one, then closes. Requests sent after it are not processed.
- A response ended with trailers left its request behind in the connection,
  one per request on a kept-alive connection, and ignored a pending close, so
  the connection stayed open after the last response. Trailers now end the
  response the same way as the last chunk of data.

## [0.10.0] - 2026-11-08

### Added

- `h1:peercert/1` returns the certificate the peer presented during the TLS
  handshake. A server handler can now read the client's certificate and
  authorize the request by mutual TLS; on a client connection it returns the
  server's certificate. The server has to ask for client certificates
  (`verify_peer` with `cacerts`) for one to be sent.

## [0.9.3] - 2026-11-08

### Fixed

- A server stopped accepting connections as soon as the process that started
  it exited. The listen socket stayed tied to that process, so starting a
  server from a short-lived process (an RPC call, a setup script, a test group
  setup) left a server that refused every new connection. The server now owns
  its listen socket and keeps serving until you stop it.

## [0.9.2] - 2026-11-05

### Fixed

- A server accepting a CONNECT tunnel could lose data. If the client started
  sending as soon as it read the 200, its first bytes could be dropped over
  TLS, leaving a gap in the tunnel or a tunnel that stalled. Over plain TCP the
  bytes were not lost, but they arrived as a socket message, so code reading
  the socket directly never saw them. Every byte now reaches the new owner in
  order, through the returned buffer or the socket. An Upgrade request without
  the `Connection: upgrade` token had the same problem. Regular upgrades were
  not affected.
- A close or socket error that arrived during the handover could be dropped, so
  the new owner was never told. It now receives it as a socket message.
- If the 101 response to an Upgrade could not be written, the connection stopped
  reading and stayed around until its idle timeout, or forever if it had none.
  It now notices the peer leaving and stops.

## [0.9.1] - 2026-08-30

### Fixed

- A chunked request body was answered `400 Chunk size is not valid hex`
  whenever a socket segment ended between the CR and LF of a chunk-size line.
  `read_size/3` had no clause for a trailing lone CR and treated it as a bad
  digit instead of waiting for the LF; the chunk-data and extension paths
  already handled that split. Large uploads in many chunks tripped it under
  load. `h1_parse:parse_chunk/1,2` returned `{error, invalid_chunk_size}` on
  the same input and now returns `{more, Data}`.

## [0.9.0] - 2026-08-11

### Added

- `h1:serve_socket/2`: run the server loop on a socket the caller already
  accepted (and, for TLS, already handshaked and ALPN-negotiated). h1 does not
  handshake again, so one TLS port can dispatch `h2` and `http/1.1` sockets to
  their own library. The returned process is linked to the caller and owns the
  socket; it closes it when it exits, and it exits when the caller does. These
  connections belong to no listener, so `stop_server/1` does not close them.
- `max_request_line_size` (default 8 KiB): a real total request-line cap
  (method + SP + target + SP + version), checked both while the line is still
  unterminated and once it is complete. `max_line_length` only ever bounded an
  unterminated line, so a complete over-long request line passed it. Breaching
  it gives `request_line_too_long` → 414. The `?H1_MAX_URI_SIZE` (8 KiB) and
  `?H1_MAX_METHOD_SIZE` (16 B) macros were *not* promoted to options; they
  still cap their own pieces first, so an over-long target keeps reporting
  `uri_too_long`.
- `verify` server option (default `verify_none`). `verify => verify_peer`
  requires `cacerts` — a server configured for client authentication without a
  trust anchor is rejected with `{error, verify_peer_requires_cacerts}` rather
  than listening with authentication silently disabled — and implies
  `fail_if_no_peer_cert`, which `ssl_opts` can still override.

### Changed

- A server now answers a malformed or over-limit request with the status
  `h1_error` maps it to (431, 414, 413, 400, 505) plus `Connection: close`,
  then closes; previously the client saw a bare TCP/TLS close. The response is
  followed by the usual bounded inbound drain, so a 413 is not reset away
  mid-upload. Reasons that classify as timeouts or closes, and breaches that
  trip after response bytes are already on the wire, still close without an
  answer.
- `server_opts()` declares every option `start_server/2` accepts:
  `max_line_length`, `max_request_line_size`, `max_empty_lines`,
  `max_header_name_size`, `max_header_value_size`, `max_headers`, `pipeline`,
  `lingering_timeout` and `verify`. They were accepted but undeclared.

### Fixed

- `start_server/2,3` now honours `cacerts` in `ssl` mode. The option was
  declared in `server_opts()` and dropped when building the listen options, so
  a server configured for mutual TLS accepted any client.

## [0.8.0] - 2026-08-07

### Added

- `h1:peername/1`: address and port of the connected peer, recorded when the
  connection starts. Works on server and client connections.
- `h1:send_informational/4`: interim (1xx) responses, e.g. 103 Early Hints,
  ahead of the final response. Callable several times per stream; rejects 101
  (the Upgrade path), calls after the final response headers, and HTTP/1.0
  clients (RFC 9110 §15.2).
- `h1:stop_accepting/1`: close the listen socket and acceptor pool while
  continuing to serve established connections (graceful drain). Synchronous.

### Changed

- `h1:stop_server/1` is now synchronous and closes accepted connections. The
  listener tracks every accepted connection; stop closes the listen socket,
  the acceptors, and each connection (kept-alive and in-flight included)
  before returning. Previously only the listen socket and acceptors were
  closed, so kept-alive clients were still served by a stopped server.

### Fixed

- Client: bytes buffered behind an interim (1xx) response are no longer
  dropped when the response parser is reset. A segment carrying several 1xx
  responses, or a 1xx and the final response together, is now fully parsed;
  previously everything after the first 1xx in the segment was lost.

## [0.7.1] - 2026-07-05

### Fixed

- `start_server/2,3` now forwards `max_body_size` to the connection. The option
  was documented as a listener option and accepted by the parser, but
  `spawn_listener/4` dropped it from the connection opts, so a server was always
  capped at the 8 MB default and could not raise or disable it. Bodies over 8 MB
  failed with `body_too_large` and closed the socket regardless of the
  configured value.

## [0.7.0] - 2026-06-15

### Fixed

- The early-response inbound drain no longer resets the connection when the
  upload outlives the drain bound. The bound was a hardcoded 5 s
  `lingering_timeout` that was not even wired through `start_server`, so a large
  body over a slow link kept uploading when the timer fired and the server
  closed with unread data, sending RST and losing the response (e.g. a 413). The
  drain is now a configurable `{MaxBytes, MaxMs}` budget defaulting to
  `{infinity, 30000}`.

### Added

- `early_response_drain` listener option: a `{MaxBytes, MaxMs}` budget bounding
  the early-response inbound drain (either component may be `infinity`; `0`
  disables the drain). Default `{infinity, 30000}`.
- `h1:respond/6` takes a per-response options map; `early_response_drain`
  overrides the listener budget for that response.

### Changed

- The early-response drain default rose from 5 s to 30 s (no byte cap), matching
  nginx's `lingering_time`, so large uploads on slow links deliver the response.
- `lingering_timeout => Ms` is still accepted as the time-only form of
  `early_response_drain` (`{infinity, Ms}`) and is now honored by `start_server`.

## [0.6.2] - 2026-06-12

### Fixed

- A server responding before the request body is fully read (e.g. rejecting an
  oversized upload with 413) no longer resets the connection mid-upload. h1 now
  adds `Connection: close`, sends the response, half-closes the write side, and
  drains the remaining inbound body before closing, so the client receives the
  response. The drain is bounded by the new `lingering_timeout` option (default
  5 s) and discarded bytes are not parsed, so a large leftover body cannot trip
  `max_body_size`.

## [0.6.1] - 2026-06-10

### Fixed

- `h1:accept_upgrade/3` now strips any caller-supplied `Connection` or
  `Upgrade` headers (case-insensitive) from ExtraHeaders before adding
  its own, so the 101 response carries exactly one of each with h1's
  canonical values. Previously a caller passing them produced duplicate
  headers, which spec-strict WebSocket clients (Safari, undici) reject.

## [0.6.0] - 2026-06-05

### Added

- `max_header_block_size` bounds the total bytes of a message's header
  block (default 64 KB), configurable on `start_server`/`connect`. It
  covers request and response headers and trailers. Over-limit input is
  rejected with `header_block_too_large`, which maps to HTTP 431.

### Changed

- Less per-request work on the hot paths: the body is measured without
  being copied, each header line is parsed in a single scan, and the
  response header block is built in one pass. No behaviour change.

### Security

- Close an unbounded-buffer path in header parsing. A peer could otherwise
  grow the parse buffer without end by dribbling a header line that never
  terminates, or by stacking headers that each stayed under the per-field
  size and header-count limits. The new header-block cap bounds it.

## [0.5.0] - 2026-06-05

### Added

- `h1:respond/5` sends status, headers, and body in a single socket write
  and ends the stream. A `Content-Length` is added when the headers carry
  neither `Content-Length` nor `Transfer-Encoding`, so a fully-known body
  is sent fixed-length in one `gen_tcp:send` rather than the two writes
  `send_response/4` + `send_data/4` would do.

## [0.4.0] - 2026-06-04

### Changed

- Server `request` and `upgrade` events now deliver the full origin-form
  target (path plus query) as `Path`; previously the query string was
  dropped. Behavior change to the event's `Path`.

## [0.3.0] - 2026-06-02

### Added

- Listeners can bind a specific address or family. `start_server/2,3`
  accept `ip => inet:ip_address()` (an 8-tuple selects IPv6) and
  `inet6 => boolean()` (bind the IPv6 wildcard `::`) for both the `tcp`
  and `ssl` transports.

## [0.2.3] - 2026-05-28

### Changed

- Build and dialyzer clean on OTP 27, 28 and 29. Replaces the legacy
  `catch Expr` operator (removed in OTP 29) with `try ... catch _:_ -> ok end`,
  retypes `upgrade_from` as `gen_statem:from()`, and drops a handful of
  unreachable clauses surfaced by `unmatched_returns`.

### Tests / CI

- Interop suite's `docker_run` now picks the last non-empty stdout line
  as the container id so cold image pulls don't confuse it.
- New GitHub Actions matrix runs build, xref, dialyze and tests on
  OTP 27, 28 and 29 (rebar3 3.27.0).

## [0.2.2] - 2026-05-20

### Security

- Reject chunked bodies whose declared chunk size exceeds `max_body_size`
  before buffering, and cap the chunk-extension scan at 4096 bytes. Both
  paths previously let a peer grow the parser buffer without bound.
- Enforce `max_empty_lines` using the parser's persistent counter so a
  peer can no longer bypass the limit by dripping one blank line per packet
  (bare-CRLF lines are now counted too).
- Keep the socket passive after an Upgrade / CONNECT is detected until the
  handler accepts, so tunnel bytes are no longer re-parsed as HTTP.
- `recv_capsule/4` now honors the overall timeout across reads and caps the
  partial buffer at 16 MB (`capsule_too_large`).
- Acceptor backs off on unknown accept errors instead of spinning at 100% CPU.

### Fixed

- `wait_connected/1,2` could hang: waiters were stored with a malformed
  reply tag, so `gen_statem:reply` never reached the caller.
- Server stream map leaked one closed-stream entry per keep-alive request;
  streams are now dropped once both directions finish.
- Chunked response framing over a non-chunked `Transfer-Encoding` now
  appends `chunked` to the header so it matches the wire bytes.
- Partial response status line returns `more` instead of `bad_request`.
- Connection policy (keep-alive / close) is resolved before the `request`
  event is emitted, so handlers see consistent state.
- Server loop notifies the handler with `stream_reset` when the connection
  dies mid-stream, preventing an orphaned handler from hanging.
- `stop_server/1` erases the `persistent_term` entry created by
  `start_server/3`.
- `set_active_once` synthesizes a close event when re-arming the socket
  fails, so the connection shuts down promptly instead of stalling.

## [0.2.1] - 2026-04-19

### Fixed

- `h1:upgrade/4` crash when the `:path` pseudo-header is supplied (dead-code
  path in `handle_client_upgrade/4` eagerly encoded pseudo-headers before
  `upgrade_wire/1` stripped them).

## [0.2.0] - 2026-04-19

### Added

- `h1:accept_connect/3,4`: server-side reply of `200 Connection
  Established` to a classic HTTP/1.1 CONNECT with atomic raw-socket
  handoff (RFC 9110 §9.3.6, RFC 9112 §3.2.3). Mirrors
  `h1:accept_upgrade/3` but writes status 200 and injects no
  Connection/Upgrade/framing headers, so bytes past the terminating
  CRLF belong to the tunnel.

## [0.1.1] — 2026-04-19

### Changed

- Hex package name is **`erlang_h1`** (the short `h1` is already taken
  on hex.pm). The OTP application, module atom, and public API are
  unchanged — call sites continue to use `h1:connect/2` etc.

## [0.1.0] — 2026-04-19

Initial release.

### HTTP/1.1 core

- Streaming pure-Erlang parser covering RFC 9110 / RFC 9112: request
  and response lines, chunked transfer, trailers, obs-fold, 100-continue,
  absolute-form / asterisk / authority request targets.
- Request / response / chunk / trailer encoder with CRLF-injection
  guards on header names, methods, paths, and reason phrases.
- RFC 9297 capsule codec (`h1_capsule`) wire-compatible with the
  equivalent module in `erlang_h2`.
- `h1_connection` `gen_statem` running in both client and server modes
  with keep-alive, pipelining (in-order response delivery on the
  server), `Expect: 100-continue`, and Upgrade / 101 Switching
  Protocols with socket handoff.

### Public API

- `h1` module mirrors the surface of `h2` and `quic_h3` so callers can
  swap protocols: `connect`, `request`, `send_data`, `send_trailers`,
  `cancel`, `goaway`, `close`, `start_server`, `stop_server`,
  `send_response`, plus H1-specific `upgrade`, `accept_upgrade`,
  `continue`, `pipeline`.
- Event messages (`{h1, Conn, Event}`) match the `h2` / `h3` shape,
  with an extra `{upgrade, ...}` / `{upgraded, ...}` pair for the
  101 handoff.

### Hardening

- **Smuggling guards (RFC 9112 §6.1).** Reject messages carrying both
  `Content-Length` and `Transfer-Encoding: chunked`; reject differing
  `Content-Length` values across duplicates or in a comma-list; reject
  `Transfer-Encoding` on HTTP/1.0.
- **DoS guards.** Chunk-size hex capped at 16 digits; configurable
  `max_body_size` enforced per stream; idle and request timers armed
  as `gen_statem` timeouts (slowloris guard).
- **Field validation.** Encoder rejects CRLF in header names, methods,
  paths, and reason phrases; parser rejects forbidden fields in
  trailers per RFC 9110 §6.5.1; obs-fold re-validates the unfolded
  value against `max_header_value_size`.
- **Response framing (RFC 9110 §6.3).** HEAD / 1xx / 204 / 304
  responses are body-less regardless of framing headers;
  close-delimited bodies finalise on socket close.
- **TLS defaults.** Client connects with `verify_peer` + OS CA trust +
  hostname check + automatic SNI; user-supplied `ssl_opts` win on
  every key.
- **Host enforcement.** Client auto-adds the `Host:` header from the
  connect hostname; server rejects HTTP/1.1 requests missing `Host`
  with 400 and closes the connection.

### Listener + client integration

- Built-in acceptor pool + listener (`h1_acceptor`, `h1_listener`) and
  per-connection server loop (`h1_server`) that preserves pipelined
  response byte order on the wire (RFC 9112 §9.3).
- Client connect helper (`h1_client`) drives TCP / TLS handshake,
  socket ownership, and `wait_connected` synchronisation.
- Reference `ranch_protocol` module + docs covering drop-in Ranch
  integration and ALPN multiplexing with `h2`.

### Tests

- 52 EUnit tests + 4 PropEr roundtrip properties.
- 149 Common Test cases across parser, encoder, capsule codec,
  connection state machine, end-to-end client/server, Upgrade +
  capsule exchange, Ranch integration, compliance vectors
  (smuggling / framing / chunked / DoS) and interop (curl, plus
  `python:3-alpine` and `nginx:alpine` under Docker).

### Documentation

- `README.md` — install, quickstart, full client & server walkthroughs,
  TLS guidance, tuning, events and error reference, Ranch snippet.
- `docs/features.md` — RFC coverage, in-scope vs. intentionally
  out-of-scope, internal module map.
- `docs/ranch.md` — production-shape protocol module, ALPN multiplex,
  graceful drain, gotchas.

[0.1.0]: https://github.com/benoitc/erlang_h1/releases/tag/0.1.0
[0.1.1]: https://github.com/benoitc/erlang_h1/releases/tag/0.1.1
[0.2.0]: https://github.com/benoitc/erlang_h1/releases/tag/0.2.0
[0.2.1]: https://github.com/benoitc/erlang_h1/releases/tag/0.2.1
[0.2.2]: https://github.com/benoitc/erlang_h1/releases/tag/0.2.2
