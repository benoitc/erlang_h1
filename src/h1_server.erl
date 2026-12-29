%% Copyright (c) 2026 Benoit Chesneau.
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc HTTP/1.1 server connection loop.
%%
%% Each accepted connection spawns an h1_server process. It owns the
%% socket, performs the TLS handshake (in ssl mode), starts an
%% h1_connection in server mode, caches `peer' and `peercert' once for
%% the lifetime of the connection, and dispatches request events to the
%% user handler.
%%
%% == Handler forms ==
%%
%% <ul>
%%   <li>`fun(Conn, StreamId, Method, Path, Headers)' or `Mod:handle_request/5'
%%       (existing 5-arity form, unchanged).</li>
%%   <li>`fun(Conn, StreamId, Method, Path, Headers, ConnInfo)' or
%%       `Mod:handle_request/6', where
%%       `ConnInfo = #{peer := Peer, peercert := PeerCert}' carries the cached
%%       results of `h1:peername/1' and `h1:peercert/1' captured once when the
%%       connection started.</li>
%% </ul>
%%
%% == Handler modes (`handler_mode' server option) ==
%%
%% <ul>
%%   <li>`spawn' (default): each request runs in a freshly `spawn_monitor'ed
%%       process that receives body, trailer and reset events as
%%       `{h1_stream, StreamId, {data, Data, End} | {trailers, T} | {stream_reset, R}}'.</li>
%%   <li>`inline': the handler is invoked directly inside the per-connection
%%       `h1_server' process without spawning an intermediate process. An
%%       inline handler may:
%%       <ol>
%%         <li>Handle the request synchronously inside `h1_server' (direct
%%             inline mode) and return any term other than the delegation
%%             tuples below (such as `ok').
%%             <ul>
%%               <li><b>Mailbox contract:</b> read body, trailer and reset
%%                   events selectively for the current `StreamId' as
%%                   `{h1, Conn, {data, StreamId, Data, End}}',
%%                   `{h1, Conn, {trailers, StreamId, Trailers}}', and
%%                   `{h1, Conn, {stream_reset, StreamId, Reason}}'. Always
%%                   match `{stream_reset, StreamId, Reason}' and return
%%                   promptly so peer disconnects, request timeouts, mid-body
%%                   parse errors, `h1:stop_server/1', and `h1:serve_socket/2'
%%                   caller exits unblock the handler cleanly.</li>
%%               <li><b>Leave connection signals untouched:</b> do not match
%%                   catch-all clauses that consume `{h1, Conn, {closed, _}}',
%%                   `{h1, Conn, {upgraded | connected, ...}}', or
%%                   `{'EXIT', _, _}'; `h1_server' handles them once the
%%                   handler returns (and also checks connection/caller
%%                   liveness before re-entering its idle wait).</li>
%%               <li><b>Lifecycle under `h1:serve_socket/2':</b>
%%                   `h1_connection' monitors the caller directly, so caller
%%                   death closes the socket immediately and delivers
%%                   `{h1, Conn, {stream_reset, StreamId, caller_down}}' even
%%                   while a direct inline handler is running (unless the
%%                   socket was already handed off via Upgrade or CONNECT).</li>
%%             </ul>
%%         </li>
%%         <li>Spawn its own per-request worker `Pid' (avoiding double-spawn
%%             in embedders such as Livery) and return `{h1_stream, Pid}' /
%%             `{h1_stream, Pid, MRef}' (to have `h1_server' monitor `Pid' and
%%             forward `{h1_stream, StreamId, ...}' events until `Pid' exits)
%%             or `{h1, Pid}' / `{h1, Pid, MRef}' (to forward raw
%%             `{h1, Conn, {data | trailers | stream_reset, StreamId, ...}}'
%%             events until `Pid' exits).</li>
%%       </ol>
%%       In both modes pipelined requests remain strictly serialized one at a
%%       time in request order (RFC 9112 §9.3.2).</li>
%% </ul>
-module(h1_server).

-export([init_accepted/6]).
-export([init_serve/5]).

-type transport() :: gen_tcp | ssl.
-type event_format() :: h1_stream | h1.

-type resolved_handler() ::
    {fun5, fun((h1:connection(), h1:stream_id(), binary(), binary(),
                h1:headers()) -> any())}
  | {fun6, fun((h1:connection(), h1:stream_id(), binary(), binary(),
                h1:headers(), h1:handler_conn_info()) -> any())}
  | {mod5, module()}
  | {mod6, module()}.

-record(srv, {
    conn            :: pid(),
    handler         :: resolved_handler(),
    mode = spawn    :: h1:handler_mode(),
    flow = auto     :: auto | manual,
    parent          :: undefined | pid(),
    conn_info       :: h1:handler_conn_info()
}).

%% @doc Serve a socket the caller already accepted (and, for TLS, already
%% handshaked). Waits for `h1:serve_socket/2' to transfer socket ownership,
%% then runs the same connection loop as an accepted connection — no
%% handshake, no listener registration.
-spec init_serve(term(), transport(), term(), map(), map()) -> ok.
init_serve(Socket, Transport, Handler, ConnOpts, ServerOpts) ->
    %% Linked to the caller (h1:serve_socket/2) and to the h1_connection.
    %% Trap exits so a connection that stops with `{shutdown, peer_closed}'
    %% ends this loop quietly instead of taking the caller down with it;
    %% the caller's own exit is handled in connection_loop_idle/1 and
    %% connection_loop/1.
    process_flag(trap_exit, true),
    Parent = maps:get(caller, ServerOpts, undefined),
    receive
        {h1_server, socket_ready} ->
            run_connection(Socket, Transport, Handler, ConnOpts, ServerOpts);
        {h1_server, transfer_failed} ->
            ok;
        {'EXIT', Parent, _Reason} when Parent =/= undefined ->
            close(Transport, Socket)
    after 5000 ->
        close(Transport, Socket)
    end.

-spec init_accepted(pid(), term(), transport(), term(), map(), map()) -> ok.
init_accepted(_Parent, Socket, Transport, Handler, ConnOpts, ServerOpts) ->
    receive
        {h1_acceptor, socket_ready} ->
            handle_accepted(Socket, Transport, Handler, ConnOpts, ServerOpts);
        {h1_acceptor, transfer_failed} ->
            ok
    after 5000 ->
        close(Transport, Socket)
    end.

handle_accepted(Socket, ssl, Handler, ConnOpts, ServerOpts) ->
    HandshakeTimeout = maps:get(handshake_timeout, ServerOpts, 30000),
    case ssl:handshake(Socket, HandshakeTimeout) of
        {ok, TlsSocket} ->
            run_connection(TlsSocket, ssl, Handler, ConnOpts, ServerOpts);
        {error, _Reason} ->
            _ = ssl:close(Socket),
            ok
    end;
handle_accepted(Socket, gen_tcp, Handler, ConnOpts, ServerOpts) ->
    run_connection(Socket, gen_tcp, Handler, ConnOpts, ServerOpts).

run_connection(Socket, Transport, Handler, ConnOpts, ServerOpts) ->
    %% The loop is linked to its h1_connection. Trap its exit so the events
    %% it sent before stopping (a stream reset, a close) are still read and
    %% forwarded to the handler, instead of this loop dying with them unread.
    process_flag(trap_exit, true),
    case h1_connection:start_link(server, Socket, self(), ConnOpts) of
        {ok, Conn} ->
            ConnInfo = cache_conn_info(Conn),
            case transfer(Transport, Socket, Conn) of
                ok ->
                    case h1_connection:activate(Conn) of
                        ok ->
                            notify_listener(ServerOpts, Conn),
                            Srv = #srv{
                                conn = Conn,
                                handler = resolve_handler(Handler),
                                mode = handler_mode(ServerOpts),
                                flow = maps:get(flow_control, ConnOpts, auto),
                                parent = maps:get(caller, ServerOpts, undefined),
                                conn_info = ConnInfo
                            },
                            connection_loop_idle(Srv);
                        {error, _} ->
                            try h1_connection:close(Conn) catch _:_ -> ok end
                    end;
                {error, _} ->
                    try h1_connection:close(Conn) catch _:_ -> ok end,
                    close(Transport, Socket)
            end;
        {error, _Reason} ->
            close(Transport, Socket)
    end.

cache_conn_info(Conn) ->
    Peer = try h1_connection:peername(Conn)
           catch exit:_ -> {error, closed}
           end,
    PeerCert = h1_connection:peercert(Conn),
    #{peer => Peer, peercert => PeerCert}.

handler_mode(ServerOpts) ->
    case maps:get(handler_mode, ServerOpts, spawn) of
        spawn  -> spawn;
        inline -> inline
    end.

resolve_handler(Fun) when is_function(Fun, 5) -> {fun5, Fun};
resolve_handler(Fun) when is_function(Fun, 6) -> {fun6, Fun};
resolve_handler(Mod) when is_atom(Mod) ->
    _ = code:ensure_loaded(Mod),
    case erlang:function_exported(Mod, handle_request, 6) of
        true  -> {mod6, Mod};
        false -> {mod5, Mod}
    end.

%% Tell the listener which h1_connection serves this loop, so stopping
%% the server can close it (and its socket) synchronously.
notify_listener(#{listener := Listener}, Conn) when is_pid(Listener) ->
    Listener ! {h1_conn_up, self(), Conn},
    ok;
notify_listener(_, _Conn) ->
    ok.

transfer(gen_tcp, Socket, Pid) -> gen_tcp:controlling_process(Socket, Pid);
transfer(ssl, Socket, Pid) -> ssl:controlling_process(Socket, Pid).

close(gen_tcp, Sock) -> _ = gen_tcp:close(Sock), ok;
close(ssl, Sock) -> _ = ssl:close(Sock), ok.

%% ----------------------------------------------------------------------------
%% Event loop
%% ----------------------------------------------------------------------------

%% Wait for the next request when the mailbox had no pipelined request
%% queued behind the previous handler. Because nothing waited while a prior
%% handler could have cancelled it, we can dispatch directly without a
%% synchronous `h1_connection:stream_open/2' round-trip.
connection_loop_idle(#srv{conn = Conn, parent = Parent} = Srv) ->
    receive
        {h1, Conn, {request, StreamId, Method, Path, Headers}} ->
            dispatch(StreamId, Method, Path, Headers, Srv, false);
        {h1, Conn, {upgrade, StreamId, _Proto, Method, Path, Headers}} ->
            %% Hand the upgrade request to the user handler exactly as a
            %% regular request: it can inspect `Upgrade:' in Headers
            %% and call `h1:accept_upgrade/3' to switch protocols.
            dispatch(StreamId, Method, Path, Headers, Srv, false);
        {h1, Conn, {upgraded, _StreamId, _Proto, _Sock, _Buf}} ->
            ok;
        {h1, Conn, {upgraded, _StreamId, _Proto, _Sock, _Buf, _Hs}} ->
            ok;
        {h1, Conn, {connected, _StreamId, _Transport, _Sock, _Buf}} ->
            ok;
        {h1, Conn, {goaway, _, _}} ->
            ok;
        {h1, Conn, {closed, _Reason}} ->
            ok;
        {'EXIT', Conn, _Reason} ->
            ok;
        {'EXIT', Parent, _Reason} when Parent =/= undefined ->
            %% The caller of `h1:serve_socket/2' is gone: close the connection.
            close_connection(Conn);
        _Other ->
            connection_loop_idle(Srv)
    end.

%% Entered immediately after a handler finishes. Any request already queued
%% in the mailbox arrived while the previous handler was still running, so
%% that handler may have cancelled it or closed the connection before
%% exiting — check `h1_connection:stream_open/2' for queued requests, then
%% transition to `connection_loop_idle/1' once the mailbox is drained.
connection_loop(Srv) ->
    connection_loop(Srv, false).

connection_loop(#srv{conn = Conn, parent = Parent} = Srv, CheckAlive) ->
    receive
        {h1, Conn, {request, StreamId, Method, Path, Headers}} ->
            dispatch(StreamId, Method, Path, Headers, Srv, true);
        {h1, Conn, {upgrade, StreamId, _Proto, Method, Path, Headers}} ->
            dispatch(StreamId, Method, Path, Headers, Srv, true);
        {h1, Conn, {upgraded, _StreamId, _Proto, _Sock, _Buf}} ->
            ok;
        {h1, Conn, {upgraded, _StreamId, _Proto, _Sock, _Buf, _Hs}} ->
            ok;
        {h1, Conn, {connected, _StreamId, _Transport, _Sock, _Buf}} ->
            ok;
        {h1, Conn, {goaway, _, _}} ->
            ok;
        {h1, Conn, {closed, _Reason}} ->
            ok;
        {'EXIT', Conn, _Reason} ->
            ok;
        {'EXIT', Parent, _Reason} when Parent =/= undefined ->
            close_connection(Conn);
        _Other ->
            connection_loop(Srv, CheckAlive)
    after 0 ->
        case CheckAlive of
            true  -> maybe_idle_after_inline(Srv);
            false -> connection_loop_idle(Srv)
        end
    end.

%% Guard against a direct inline handler that accidentally drained `{closed, _}'
%% or `{'EXIT', _, _}' from its mailbox before returning: never block in
%% `connection_loop_idle/1' once the connection or serve_socket caller is gone.
maybe_idle_after_inline(#srv{conn = Conn, parent = Parent} = Srv) ->
    case erlang:is_process_alive(Conn) of
        false ->
            ok;
        true when Parent =/= undefined ->
            case erlang:is_process_alive(Parent) of
                true  -> connection_loop_idle(Srv);
                false -> close_connection(Conn)
            end;
        true ->
            connection_loop_idle(Srv)
    end.

dispatch(StreamId, Method, Path, Headers, Srv, true) ->
    case h1_connection:stream_open(Srv#srv.conn, StreamId) of
        true  -> run_handler(StreamId, Method, Path, Headers, Srv);
        false -> connection_loop(Srv)
    end;
dispatch(StreamId, Method, Path, Headers,
         #srv{conn = Conn, parent = Parent} = Srv, false) ->
    %% Zero-IPC check: same-read parser errors never emit `{request, ...}' at
    %% all, and any subsequent-read abort/disconnect already queued a reset,
    %% close, or exit signal in this mailbox ahead of dispatch.
    case stream_status(Conn, StreamId, Parent) of
        open        -> run_handler(StreamId, Method, Path, Headers, Srv);
        reset       -> connection_loop(Srv);
        closed      -> ok;
        parent_down -> close_connection(Conn)
    end.

stream_status(Conn, StreamId, Parent) ->
    receive
        {h1, Conn, {stream_reset, StreamId, _}} -> reset;
        {h1, Conn, {closed, _}}                 -> closed;
        {'EXIT', Conn, _}                       -> closed;
        {'EXIT', Parent, _} when Parent =/= undefined -> parent_down
    after 0 ->
        open
    end.

run_handler(StreamId, Method, Path, Headers, #srv{mode = spawn} = Srv) ->
    {Pid, MRef} = start_handler(StreamId, Method, Path, Headers, Srv),
    pump(Srv, Pid, MRef, StreamId, h1_stream, false, false, false);
run_handler(StreamId, Method, Path, Headers,
            #srv{mode = inline, conn = Conn} = Srv) ->
    Result =
        try
            {ok, invoke(Srv#srv.handler, Conn, StreamId, Method, Path,
                        Headers, Srv#srv.conn_info)}
        catch
            Class:Reason:Stack ->
                error_logger:error_msg("h1 handler crashed: ~p:~p~n~p~n",
                                       [Class, Reason, Stack]),
                h1:internal_error(Conn, StreamId),
                crashed
        end,
    case Result of
        {ok, {h1_stream, Pid}} when is_pid(Pid) ->
            MRef = erlang:monitor(process, Pid),
            pump(Srv, Pid, MRef, StreamId, h1_stream, false, false, true);
        {ok, {h1_stream, Pid, MRef}} when is_pid(Pid), is_reference(MRef) ->
            pump(Srv, Pid, MRef, StreamId, h1_stream, false, false, true);
        {ok, {h1, Pid}} when is_pid(Pid) ->
            MRef = erlang:monitor(process, Pid),
            pump(Srv, Pid, MRef, StreamId, h1, false, false, true);
        {ok, {h1, Pid, MRef}} when is_pid(Pid), is_reference(MRef) ->
            pump(Srv, Pid, MRef, StreamId, h1, false, false, true);
        _ ->
            maybe_release_window_inline(Srv, StreamId),
            connection_loop(Srv, true)
    end.

close_connection(Conn) ->
    try h1_connection:close(Conn) catch _:_ -> ok end,
    ok.

pump(#srv{conn = Conn, parent = Parent} = Srv,
     Pid, MRef, StreamId, EventFmt, Ended, ResetSent, FailOnCrash) ->
    receive
        {h1, Conn, {data, StreamId, Data, End}} ->
            forward_event(EventFmt, Pid, Conn, StreamId, {data, Data, End}),
            pump(Srv, Pid, MRef, StreamId, EventFmt, Ended orelse End,
                 ResetSent, FailOnCrash);
        {h1, Conn, {trailers, StreamId, T}} ->
            forward_event(EventFmt, Pid, Conn, StreamId, {trailers, T}),
            pump(Srv, Pid, MRef, StreamId, EventFmt, true,
                 ResetSent, FailOnCrash);
        {h1, Conn, {stream_reset, StreamId, R}} ->
            forward_event(EventFmt, Pid, Conn, StreamId, {stream_reset, R}),
            pump(Srv, Pid, MRef, StreamId, EventFmt, true,
                 true, FailOnCrash);
        {'DOWN', MRef, process, Pid, Reason} ->
            case FailOnCrash andalso Reason =/= normal andalso Reason =/= shutdown of
                true  -> h1:internal_error(Conn, StreamId);
                false -> ok
            end,
            maybe_release_window(Srv, StreamId, Ended),
            connection_loop(Srv);
        {h1, Conn, {closed, Reason}} ->
            %% Connection gone mid-stream: unblock the handler (which may be
            %% waiting for the next body chunk) if it was not already reset.
            maybe_forward_reset(ResetSent, EventFmt, Pid, Conn, StreamId, Reason),
            ok;
        {'EXIT', Conn, Reason} ->
            maybe_forward_reset(ResetSent, EventFmt, Pid, Conn, StreamId, Reason),
            ok;
        {'EXIT', Parent, Reason} when Parent =/= undefined ->
            %% Caller of `h1:serve_socket/2' gone mid-stream: unblock the
            %% handler, then close the connection.
            maybe_forward_reset(ResetSent, EventFmt, Pid, Conn, StreamId, Reason),
            close_connection(Conn);
        {'EXIT', Pid, _Reason} ->
            %% Delegated worker was spawned with spawn_link: wait for 'DOWN'.
            pump(Srv, Pid, MRef, StreamId, EventFmt, Ended,
                 ResetSent, FailOnCrash)
    end.

maybe_forward_reset(true, _EventFmt, _Pid, _Conn, _StreamId, _Reason) ->
    ok;
maybe_forward_reset(false, EventFmt, Pid, Conn, StreamId, Reason) ->
    forward_event(EventFmt, Pid, Conn, StreamId, {stream_reset, Reason}).

-spec forward_event(event_format(), pid(), pid(), h1:stream_id(), term()) -> ok.
forward_event(h1_stream, Pid, _Conn, StreamId, Event) ->
    Pid ! {h1_stream, StreamId, Event},
    ok;
forward_event(h1, Pid, Conn, StreamId, {data, Data, End}) ->
    Pid ! {h1, Conn, {data, StreamId, Data, End}},
    ok;
forward_event(h1, Pid, Conn, StreamId, {trailers, T}) ->
    Pid ! {h1, Conn, {trailers, StreamId, T}},
    ok;
forward_event(h1, Pid, Conn, StreamId, {stream_reset, R}) ->
    Pid ! {h1, Conn, {stream_reset, StreamId, R}},
    ok.

%% A handler gone before its body was consumed must not leave the socket
%% paused (`flow_control => manual'): release the window so the rest of
%% the body is read and dropped as usual. Skip the cast when flow control
%% is `auto' or when `End = true' (or trailers/reset) already arrived.
maybe_release_window(#srv{flow = auto}, _StreamId, _Ended) ->
    ok;
maybe_release_window(_Srv, _StreamId, true) ->
    ok;
maybe_release_window(#srv{conn = Conn}, StreamId, false) ->
    receive
        {h1, Conn, {data, StreamId, _Data, true}} -> ok;
        {h1, Conn, {trailers, StreamId, _T}} -> ok;
        {h1, Conn, {stream_reset, StreamId, _R}} -> ok
    after 0 ->
        ok = h1_connection:release_window(Conn, StreamId)
    end.

maybe_release_window_inline(#srv{flow = auto}, _StreamId) ->
    ok;
maybe_release_window_inline(#srv{conn = Conn}, StreamId) ->
    receive
        {h1, Conn, {data, StreamId, _Data, true}} -> ok;
        {h1, Conn, {trailers, StreamId, _T}} -> ok;
        {h1, Conn, {stream_reset, StreamId, _R}} -> ok
    after 0 ->
        ok = h1_connection:release_window(Conn, StreamId)
    end.

start_handler(StreamId, Method, Path, Headers,
              #srv{conn = Conn, handler = Handler, conn_info = ConnInfo}) ->
    spawn_monitor(fun() ->
        try
            invoke(Handler, Conn, StreamId, Method, Path, Headers, ConnInfo)
        catch
            Class:Reason:Stack ->
                error_logger:error_msg("h1 handler crashed: ~p:~p~n~p~n",
                                       [Class, Reason, Stack]),
                h1:internal_error(Conn, StreamId)
        end
    end).

invoke({fun5, Fun}, Conn, StreamId, Method, Path, Headers, _ConnInfo) ->
    Fun(Conn, StreamId, Method, Path, Headers);
invoke({fun6, Fun}, Conn, StreamId, Method, Path, Headers, ConnInfo) ->
    Fun(Conn, StreamId, Method, Path, Headers, ConnInfo);
invoke({mod5, Mod}, Conn, StreamId, Method, Path, Headers, _ConnInfo) ->
    Mod:handle_request(Conn, StreamId, Method, Path, Headers);
invoke({mod6, Mod}, Conn, StreamId, Method, Path, Headers, ConnInfo) ->
    Mod:handle_request(Conn, StreamId, Method, Path, Headers, ConnInfo).
