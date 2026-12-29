%% Copyright (c) 2026 Benoit Chesneau.
%% SPDX-License-Identifier: Apache-2.0
%%
%%% @doc Tests for `h1_server' 6-arity cached ConnInfo handlers,
%%% `handler_mode => inline' (direct and worker delegation), and
%%% cancelled-pipelined-request handling without per-request stream_open IPC.
-module(h1_server_mode_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).

%% Module-handler callbacks (5-arity fallback tested via helper module below,
%% 6-arity tested via this module directly).
-export([handle_request/6]).

-export([
    arity6_spawn_tcp_conn_info/1,
    arity6_spawn_mtls_peercert/1,
    arity6_module_handler/1,
    inline_direct_runs_in_server_proc/1,
    inline_direct_post_and_chunked_trailers/1,
    inline_direct_crash_recovery/1,
    inline_direct_manual_flow_control/1,
    inline_direct_serve_socket/1,
    inline_direct_accept_connect/1,
    inline_worker_h1_stream_events/1,
    inline_worker_h1_raw_events/1,
    inline_worker_pipelined_order/1,
    inline_worker_crash_and_spawn_link/1,
    inline_worker_manual_flow_control_exit/1,
    inline_worker_serve_socket_caller_death/1,
    cancelled_queued_pipelined_request_not_run_spawn/1,
    cancelled_queued_pipelined_request_not_run_inline/1,
    rejected_same_read_skips_handler_spawn/1,
    rejected_same_read_skips_handler_inline/1,
    rejected_pipelined_second_request_skips_handler_spawn/1,
    rejected_pipelined_second_request_skips_handler_inline/1,
    rejected_second_read_resets_inline_handler/1,
    inline_direct_peer_disconnect_resets_and_exits/1,
    inline_direct_request_timeout_resets_and_exits/1,
    inline_direct_stop_server_resets_and_exits/1,
    inline_direct_serve_socket_caller_death_closes_immediately/1,
    inline_direct_serve_socket_handover_survives_caller_death/1,
    inline_direct_swallowed_closed_does_not_orphan/1,
    inline_direct_accept_upgrade/1,
    raw_socket_obs_fold_split_at_exact_limit/1
]).

all() ->
    Base = [arity6_spawn_tcp_conn_info,
            arity6_module_handler,
            inline_direct_runs_in_server_proc,
            inline_direct_post_and_chunked_trailers,
            inline_direct_crash_recovery,
            inline_direct_manual_flow_control,
            inline_direct_serve_socket,
            inline_direct_accept_connect,
            inline_worker_h1_stream_events,
            inline_worker_h1_raw_events,
            inline_worker_pipelined_order,
            inline_worker_crash_and_spawn_link,
            inline_worker_manual_flow_control_exit,
            inline_worker_serve_socket_caller_death,
            cancelled_queued_pipelined_request_not_run_spawn,
            cancelled_queued_pipelined_request_not_run_inline,
            rejected_same_read_skips_handler_spawn,
            rejected_same_read_skips_handler_inline,
            rejected_pipelined_second_request_skips_handler_spawn,
            rejected_pipelined_second_request_skips_handler_inline,
            rejected_second_read_resets_inline_handler,
            inline_direct_peer_disconnect_resets_and_exits,
            inline_direct_request_timeout_resets_and_exits,
            inline_direct_stop_server_resets_and_exits,
            inline_direct_serve_socket_caller_death_closes_immediately,
            inline_direct_serve_socket_handover_survives_caller_death,
            inline_direct_swallowed_closed_does_not_orphan,
            inline_direct_accept_upgrade,
            raw_socket_obs_fold_split_at_exact_limit],
    case os:find_executable("openssl") of
        false -> Base;
        _ -> [arity6_spawn_mtls_peercert | Base]
    end.

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    {ok, _} = application:ensure_all_started(h1),
    Config.

end_per_suite(_Config) ->
    ok.

%% 6-arity module handler callback
handle_request(Conn, StreamId, _Method, Path, _Headers,
               #{peer := {ok, {_IP, _Port}}, peercert := {error, no_peercert}}) ->
    h1:respond(Conn, StreamId, 200, [], <<"mod6:", Path/binary>>).

%% ----------------------------------------------------------------------------
%% 6-arity ConnInfo tests
%% ----------------------------------------------------------------------------

arity6_spawn_tcp_conn_info(_Config) ->
    Test = self(),
    Handler = fun(Conn, Id, _M, _P, _Hs, #{peer := Peer, peercert := Cert} = Info) ->
        Test ! {conn_info, Info, h1:peername(Conn), h1:peercert(Conn)},
        ?assertMatch({ok, {_, _}}, Peer),
        ?assertEqual({error, no_peercert}, Cert),
        h1:respond(Conn, Id, 200, [], <<"ok">>)
    end,
    {ok, Ref} = h1:start_server(0, #{transport => tcp, handler => Handler,
                                     acceptors => 1}),
    try
        Sock = connect_tcp(h1:server_port(Ref)),
        {ok, Local} = inet:sockname(Sock),
        lists:foreach(fun(_) ->
            ok = gen_tcp:send(Sock, req(<<"/">>)),
            ?assertEqual(resp(<<"ok">>), recv_exact(Sock, byte_size(resp(<<"ok">>)))),
            receive
                {conn_info, #{peer := P, peercert := C}, DirectP, DirectC} ->
                    ?assertEqual({ok, Local}, P),
                    ?assertEqual(DirectP, P),
                    ?assertEqual(DirectC, C)
            after 5000 -> ct:fail(no_conn_info)
            end
        end, lists:seq(1, 3)),
        gen_tcp:close(Sock)
    after
        h1:stop_server(Ref)
    end.

arity6_spawn_mtls_peercert(Config) ->
    Dir = filename:join(?config(priv_dir, Config), "h1_server_mode_mtls"),
    ok = filelib:ensure_path(Dir),
    #{ca := CA, cert := Cert, key := Key,
      client_cert := CliPem, client_key := CliKey} = make_ca_signed_certs(Dir),
    Test = self(),
    Handler = fun(Conn, Id, _M, _P, _Hs, #{peer := Peer, peercert := PeerCert}) ->
        Test ! {mtls_info, Peer, PeerCert},
        h1:respond(Conn, Id, 200, [], <<"mtls">>)
    end,
    {ok, Ref} = h1:start_server(0, #{transport => ssl,
                                     cert => Cert, key => Key,
                                     cacerts => [CA],
                                     verify => verify_peer,
                                     handler => Handler,
                                     handler_mode => inline,
                                     acceptors => 1}),
    try
        {ok, Sock} = ssl:connect("localhost", h1:server_port(Ref),
                                 [{certfile, CliPem}, {keyfile, CliKey},
                                  binary, {active, false},
                                  {verify, verify_none}], 5000),
        {ok, Local} = ssl:sockname(Sock),
        ok = ssl:send(Sock, req(<<"/">>)),
        ?assertEqual(resp(<<"mtls">>), recv_exact_ssl(Sock, byte_size(resp(<<"mtls">>)))),
        receive
            {mtls_info, Peer, PeerCert} ->
                ?assertEqual({ok, Local}, Peer),
                ?assertEqual({ok, pem_to_der(CliPem)}, PeerCert)
        after 5000 -> ct:fail(no_mtls_info)
        end,
        ssl:close(Sock)
    after
        h1:stop_server(Ref)
    end.

arity6_module_handler(_Config) ->
    {ok, Ref} = h1:start_server(0, #{transport => tcp,
                                     handler => ?MODULE,
                                     handler_mode => inline,
                                     acceptors => 1}),
    try
        Sock = connect_tcp(h1:server_port(Ref)),
        ok = gen_tcp:send(Sock, req(<<"/hello">>)),
        Expected = resp(<<"mod6:/hello">>),
        ?assertEqual(Expected, recv_exact(Sock, byte_size(Expected))),
        gen_tcp:close(Sock)
    after
        h1:stop_server(Ref)
    end.

%% ----------------------------------------------------------------------------
%% Inline direct mode tests
%% ----------------------------------------------------------------------------

%% Inline handler runs directly in the per-connection h1_server process:
%% self() stays constant across keep-alive requests (no per-request spawn).
inline_direct_runs_in_server_proc(_Config) ->
    Test = self(),
    Handler = fun(Conn, Id, _M, _P, _Hs, #{peer := {ok, _}}) ->
        Test ! {handler_pid, self()},
        h1:respond(Conn, Id, 200, [], <<"ok">>)
    end,
    {ok, Ref} = h1:start_server(0, #{transport => tcp,
                                     handler => Handler,
                                     handler_mode => inline,
                                     acceptors => 1}),
    try
        Sock = connect_tcp(h1:server_port(Ref)),
        Expected = resp(<<"ok">>),
        Pids = [begin
            ok = gen_tcp:send(Sock, req(<<"/k">>)),
            ?assertEqual(Expected, recv_exact(Sock, byte_size(Expected))),
            receive {handler_pid, P} -> P after 5000 -> ct:fail(no_pid) end
        end || _ <- lists:seq(1, 5)],
        ?assertMatch([_], lists:usort(Pids)),
        gen_tcp:close(Sock)
    after
        h1:stop_server(Ref)
    end.

%% Direct inline handler reads both content-length POST and chunked+trailers
%% directly from its mailbox as `{h1, Conn, {data | trailers, StreamId, ...}}'.
inline_direct_post_and_chunked_trailers(_Config) ->
    Handler = fun(Conn, Id, _M, _P, _Hs, _Info) ->
        {Body, Trailers} = read_inline_body(Conn, Id, [], []),
        TVal = proplists:get_value(<<"x-tag">>, Trailers, <<>>),
        h1:respond(Conn, Id, 200, [], <<Body/binary, "|", TVal/binary>>)
    end,
    {ok, Ref} = h1:start_server(0, #{transport => tcp,
                                     handler => Handler,
                                     handler_mode => inline,
                                     acceptors => 1}),
    try
        Sock = connect_tcp(h1:server_port(Ref)),
        %% Content-Length POST
        Payload = binary:copy(<<"z">>, 8192),
        ok = gen_tcp:send(Sock,
            [<<"POST /p HTTP/1.1\r\nhost: x\r\ncontent-length: 8192\r\n\r\n">>,
             Payload]),
        Exp1 = resp(<<Payload/binary, "|">>),
        ?assertEqual(Exp1, recv_exact(Sock, byte_size(Exp1))),
        %% Chunked POST with trailers on same keep-alive socket
        ok = gen_tcp:send(Sock,
            <<"POST /c HTTP/1.1\r\nhost: x\r\ntransfer-encoding: chunked\r\n"
              "trailer: x-tag\r\n\r\n5\r\nhello\r\n0\r\nx-tag: sum42\r\n\r\n">>),
        Exp2 = resp(<<"hello|sum42">>),
        ?assertEqual(Exp2, recv_exact(Sock, byte_size(Exp2))),
        gen_tcp:close(Sock)
    after
        h1:stop_server(Ref)
    end.

%% Crashing inside an inline handler must NOT kill h1_server: before response
%% sends 500 and keeps the connection alive; after partial response cuts short.
inline_direct_crash_recovery(_Config) ->
    Handler = fun(Conn, Id, _M, Path, _Hs) ->
        case Path of
            <<"/boom">> -> error(boom);
            <<"/partial">> ->
                ok = h1:send_response(Conn, Id, 200, []),
                ok = h1:send_data(Conn, Id, <<"one">>, false),
                error(boom_mid);
            <<"/ok">> ->
                h1:respond(Conn, Id, 200, [], <<"alive">>)
        end
    end,
    {ok, Ref} = h1:start_server(0, #{transport => tcp,
                                     handler => Handler,
                                     handler_mode => inline,
                                     acceptors => 1}),
    try
        Sock1 = connect_tcp(h1:server_port(Ref)),
        ok = gen_tcp:send(Sock1, req(<<"/boom">>)),
        Exp500 = <<"HTTP/1.1 500 Internal Server Error\r\ncontent-length: 21\r\n"
                   "content-type: text/plain\r\n\r\nInternal Server Error">>,
        ?assertEqual(Exp500, recv_exact(Sock1, byte_size(Exp500))),
        %% Connection is still alive for the next request
        ok = gen_tcp:send(Sock1, req(<<"/ok">>)),
        ?assertEqual(resp(<<"alive">>), recv_exact(Sock1, byte_size(resp(<<"alive">>)))),
        gen_tcp:close(Sock1),

        Sock2 = connect_tcp(h1:server_port(Ref)),
        ok = gen_tcp:send(Sock2, req(<<"/partial">>)),
        ExpCut = <<"HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n3\r\none\r\n">>,
        ?assertEqual({closed, ExpCut}, recv_all(Sock2)),
        gen_tcp:close(Sock2)
    after
        h1:stop_server(Ref)
    end.

%% Direct inline handler with flow_control => manual: consuming works, and
%% returning early without reading releases the window so the upload drains.
inline_direct_manual_flow_control(_Config) ->
    Handler = fun(Conn, Id, _M, Path, _Hs) ->
        case Path of
            <<"/consume">> ->
                N = consume_inline(Conn, Id, 0),
                h1:respond(Conn, Id, 200, [], integer_to_binary(N));
            <<"/abandon">> ->
                ok
        end
    end,
    {ok, Ref} = h1:start_server(0, #{transport => tcp,
                                     handler => Handler,
                                     handler_mode => inline,
                                     flow_control => manual,
                                     recv_window => 16384,
                                     max_body_size => 4 * 1024 * 1024,
                                     acceptors => 1}),
    try
        Sock = connect_tcp(h1:server_port(Ref)),
        Size = 256 * 1024,
        Body = binary:copy(<<"m">>, Size),
        Sender = spawn(fun() ->
            send_pieces(Sock, iolist_to_binary(
                [<<"POST /consume HTTP/1.1\r\nhost: x\r\ncontent-length: ">>,
                 integer_to_binary(Size), <<"\r\n\r\n">>, Body]))
        end),
        Exp = resp(integer_to_binary(Size)),
        ?assertEqual(Exp, recv_exact(Sock, byte_size(Exp))),
        MRef = monitor(process, Sender),
        receive {'DOWN', MRef, process, Sender, _} -> ok after 5000 -> ct:fail(stuck) end,
        gen_tcp:close(Sock),

        %% Abandoned body: inline handler returns without reading -> window
        %% released so client upload finishes instead of stalling.
        Sock2 = connect_tcp(h1:server_port(Ref)),
        Test = self(),
        S2 = spawn(fun() ->
            Res = send_pieces(Sock2, iolist_to_binary(
                [<<"POST /abandon HTTP/1.1\r\nhost: x\r\ncontent-length: ">>,
                 integer_to_binary(Size), <<"\r\n\r\n">>, Body])),
            Test ! {sent2, Res}
        end),
        receive {sent2, ok} -> ok after 5000 -> exit(S2, kill), ct:fail(window_stalled) end,
        gen_tcp:close(Sock2)
    after
        h1:stop_server(Ref)
    end.

inline_direct_serve_socket(_Config) ->
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {packet, raw},
                                 {reuseaddr, true}]),
    {ok, {_, Port}} = inet:sockname(L),
    Test = self(),
    try
        Sock = connect_tcp(Port),
        {ok, Accepted} = gen_tcp:accept(L, 5000),
        Handler = fun(Conn, Id, _M, Path, _Hs, #{peer := {ok, _}}) ->
            Test ! {serve_inline_pid, self()},
            h1:respond(Conn, Id, 200, [], Path)
        end,
        {ok, SrvPid} = h1:serve_socket(Accepted, #{handler => Handler,
                                                   handler_mode => inline}),
        ok = gen_tcp:send(Sock, req(<<"/served">>)),
        Exp = resp(<<"/served">>),
        ?assertEqual(Exp, recv_exact(Sock, byte_size(Exp))),
        receive {serve_inline_pid, P} -> ?assertEqual(SrvPid, P)
        after 5000 -> ct:fail(no_pid)
        end,
        gen_tcp:close(Sock)
    after
        gen_tcp:close(L)
    end.

inline_direct_accept_connect(_Config) ->
    Handler = fun(Conn, Id, <<"CONNECT">>, _Auth, _Hs, _Info) ->
        {ok, gen_tcp, Sock, Buf} = h1:accept_connect(Conn, Id, []),
        ok = gen_tcp:send(Sock, <<"tunnel:", Buf/binary>>),
        gen_tcp:close(Sock)
    end,
    {ok, Ref} = h1:start_server(0, #{transport => tcp,
                                     handler => Handler,
                                     handler_mode => inline,
                                     acceptors => 1}),
    try
        Sock = connect_tcp(h1:server_port(Ref)),
        ok = gen_tcp:send(Sock, <<"CONNECT h:443 HTTP/1.1\r\nhost: h:443\r\n\r\nhi">>),
        ?assertEqual({closed, <<"HTTP/1.1 200 Connection Established\r\n\r\ntunnel:hi">>},
                     recv_all(Sock)),
        gen_tcp:close(Sock)
    after
        h1:stop_server(Ref)
    end.

%% ----------------------------------------------------------------------------
%% Inline delegated worker tests ({h1_stream, Pid} / {h1, Pid})
%% ----------------------------------------------------------------------------

inline_worker_h1_stream_events(_Config) ->
    Handler = fun(Conn, Id, _M, _P, _Hs, #{peer := {ok, _}}) ->
        {Pid, MRef} = spawn_monitor(fun() ->
            {Body, Trailers} = read_stream_body(Id, [], []),
            TVal = proplists:get_value(<<"x-t">>, Trailers, <<>>),
            h1:respond(Conn, Id, 200, [], <<Body/binary, ":", TVal/binary>>)
        end),
        {h1_stream, Pid, MRef}
    end,
    {ok, Ref} = h1:start_server(0, #{transport => tcp,
                                     handler => Handler,
                                     handler_mode => inline,
                                     acceptors => 1}),
    try
        Sock = connect_tcp(h1:server_port(Ref)),
        ok = gen_tcp:send(Sock,
            <<"POST /w HTTP/1.1\r\nhost: x\r\ntransfer-encoding: chunked\r\n"
              "trailer: x-t\r\n\r\n4\r\nwork\r\n0\r\nx-t: ok\r\n\r\n">>),
        Exp = resp(<<"work:ok">>),
        ?assertEqual(Exp, recv_exact(Sock, byte_size(Exp))),
        gen_tcp:close(Sock)
    after
        h1:stop_server(Ref)
    end.

inline_worker_h1_raw_events(_Config) ->
    Handler = fun(Conn, Id, _M, _P, _Hs, _Info) ->
        Pid = spawn(fun() ->
            {Body, Trailers} = read_inline_body(Conn, Id, [], []),
            TVal = proplists:get_value(<<"x-t">>, Trailers, <<>>),
            h1:respond(Conn, Id, 200, [], <<Body/binary, ":", TVal/binary>>)
        end),
        {h1, Pid}
    end,
    {ok, Ref} = h1:start_server(0, #{transport => tcp,
                                     handler => Handler,
                                     handler_mode => inline,
                                     acceptors => 1}),
    try
        Sock = connect_tcp(h1:server_port(Ref)),
        ok = gen_tcp:send(Sock,
            <<"POST /w HTTP/1.1\r\nhost: x\r\ntransfer-encoding: chunked\r\n"
              "trailer: x-t\r\n\r\n3\r\nraw\r\n0\r\nx-t: yes\r\n\r\n">>),
        Exp = resp(<<"raw:yes">>),
        ?assertEqual(Exp, recv_exact(Sock, byte_size(Exp))),
        gen_tcp:close(Sock)
    after
        h1:stop_server(Ref)
    end.

%% Pipelined requests with delegated workers stay strictly in request order.
inline_worker_pipelined_order(_Config) ->
    Handler = fun(Conn, Id, _M, Path, _Hs, _Info) ->
        Pid = spawn(fun() ->
            case Path of
                <<"/slow">> -> timer:sleep(100);
                _ -> ok
            end,
            h1:respond(Conn, Id, 200, [], Path)
        end),
        {h1_stream, Pid}
    end,
    {ok, Ref} = h1:start_server(0, #{transport => tcp,
                                     handler => Handler,
                                     handler_mode => inline,
                                     acceptors => 1}),
    try
        Sock = connect_tcp(h1:server_port(Ref)),
        ok = gen_tcp:send(Sock, [req(<<"/slow">>), req(<<"/fast">>)]),
        Exp = <<(resp(<<"/slow">>))/binary, (resp(<<"/fast">>))/binary>>,
        ?assertEqual(Exp, recv_exact(Sock, byte_size(Exp))),
        gen_tcp:close(Sock)
    after
        h1:stop_server(Ref)
    end.

%% Delegated worker spawned with spawn_link exiting normally must not kill the
%% connection, and a crashing delegated worker is answered with 500.
inline_worker_crash_and_spawn_link(_Config) ->
    Handler = fun(Conn, Id, _M, Path, _Hs, _Info) ->
        Pid = spawn_link(fun() ->
            case Path of
                <<"/crash">> -> exit(worker_boom);
                _ -> h1:respond(Conn, Id, 200, [], Path)
            end
        end),
        {h1_stream, Pid}
    end,
    {ok, Ref} = h1:start_server(0, #{transport => tcp,
                                     handler => Handler,
                                     handler_mode => inline,
                                     acceptors => 1}),
    try
        Sock = connect_tcp(h1:server_port(Ref)),
        ok = gen_tcp:send(Sock, req(<<"/one">>)),
        ?assertEqual(resp(<<"/one">>), recv_exact(Sock, byte_size(resp(<<"/one">>)))),
        ok = gen_tcp:send(Sock, req(<<"/crash">>)),
        Exp500 = <<"HTTP/1.1 500 Internal Server Error\r\ncontent-length: 21\r\n"
                   "content-type: text/plain\r\n\r\nInternal Server Error">>,
        ?assertEqual(Exp500, recv_exact(Sock, byte_size(Exp500))),
        ok = gen_tcp:send(Sock, req(<<"/two">>)),
        ?assertEqual(resp(<<"/two">>), recv_exact(Sock, byte_size(resp(<<"/two">>)))),
        gen_tcp:close(Sock)
    after
        h1:stop_server(Ref)
    end.

inline_worker_manual_flow_control_exit(_Config) ->
    Handler = fun(_Conn, _Id, _M, _P, _Hs, _Info) ->
        Pid = spawn(fun() -> timer:sleep(50) end),
        {h1_stream, Pid}
    end,
    {ok, Ref} = h1:start_server(0, #{transport => tcp,
                                     handler => Handler,
                                     handler_mode => inline,
                                     flow_control => manual,
                                     recv_window => 16384,
                                     max_body_size => 4 * 1024 * 1024,
                                     acceptors => 1}),
    try
        Sock = connect_tcp(h1:server_port(Ref)),
        Size = 256 * 1024,
        Body = binary:copy(<<"w">>, Size),
        Test = self(),
        S = spawn(fun() ->
            Res = send_pieces(Sock, iolist_to_binary(
                [<<"POST /x HTTP/1.1\r\nhost: x\r\ncontent-length: ">>,
                 integer_to_binary(Size), <<"\r\n\r\n">>, Body])),
            Test ! {sent, Res}
        end),
        receive {sent, ok} -> ok after 5000 -> exit(S, kill), ct:fail(window_stalled) end,
        gen_tcp:close(Sock)
    after
        h1:stop_server(Ref)
    end.

inline_worker_serve_socket_caller_death(_Config) ->
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {packet, raw},
                                 {reuseaddr, true}]),
    {ok, {_, Port}} = inet:sockname(L),
    Test = self(),
    try
        Sock = connect_tcp(Port),
        Owner = spawn(fun() ->
            {ok, Accepted} = gen_tcp:accept(L, 5000),
            Handler = fun(_Conn, Id, _M, _P, _Hs, _Info) ->
                Pid = spawn(fun() ->
                    Test ! {worker_up, self()},
                    receive
                        {h1_stream, Id, {stream_reset, _R}} -> Test ! worker_reset
                    after 5000 -> Test ! worker_timeout
                    end
                end),
                {h1_stream, Pid}
            end,
            {ok, _Srv} = h1:serve_socket(Accepted, #{handler => Handler,
                                                     handler_mode => inline}),
            Test ! owner_ready,
            receive stop -> ok end
        end),
        receive owner_ready -> ok after 5000 -> ct:fail(no_owner) end,
        ok = gen_tcp:send(Sock, req(<<"/hold">>)),
        receive {worker_up, _} -> ok after 5000 -> ct:fail(no_worker) end,
        exit(Owner, kill),
        receive worker_reset -> ok after 5000 -> ct:fail(no_reset) end,
        ?assertEqual({error, closed}, gen_tcp:recv(Sock, 0, 5000)),
        gen_tcp:close(Sock)
    after
        gen_tcp:close(L)
    end.

%% ----------------------------------------------------------------------------
%% Cancelled queued pipelined request regression (both spawn and inline)
%% ----------------------------------------------------------------------------

%% Request 1 responds (releasing pipelined Request 2 into h1_server's mailbox),
%% then Handler 1 cancels Request 2 before exiting. Handler 2 must NEVER run.
cancelled_queued_pipelined_request_not_run_spawn(_Config) ->
    cancelled_queued_pipelined_probe(spawn).

cancelled_queued_pipelined_request_not_run_inline(_Config) ->
    cancelled_queued_pipelined_probe(inline).

cancelled_queued_pipelined_probe(Mode) ->
    Test = self(),
    Handler = fun(Conn, Id, _M, Path, _Hs) ->
        Test ! {ran, Path},
        case Path of
            <<"/one">> ->
                ok = h1:respond(Conn, Id, 200, [], <<"one">>),
                %% Give h1_connection time to parse held /two and enqueue it
                %% in h1_server's mailbox while this handler is still running.
                timer:sleep(100),
                ok = h1:cancel(Conn, Id + 1);
            <<"/two">> ->
                h1:respond(Conn, Id, 200, [], <<"two">>)
        end
    end,
    {ok, Ref} = h1:start_server(0, #{transport => tcp,
                                     handler => Handler,
                                     handler_mode => Mode,
                                     acceptors => 1}),
    try
        Sock = connect_tcp(h1:server_port(Ref)),
        ok = gen_tcp:send(Sock, [req(<<"/one">>), req(<<"/two">>)]),
        ?assertEqual({closed, resp(<<"one">>)}, recv_all(Sock)),
        receive {ran, <<"/one">>} -> ok after 5000 -> ct:fail(one_not_run) end,
        receive {ran, <<"/two">>} -> ct:fail(cancelled_request_ran)
        after 300 -> ok
        end,
        gen_tcp:close(Sock)
    after
        h1:stop_server(Ref)
    end.

%% ----------------------------------------------------------------------------
%% Finding 1 regressions: rejected requests must never invoke handlers
%% ----------------------------------------------------------------------------

rejected_same_read_skips_handler_spawn(_Config) ->
    rejected_same_read_probe(spawn).

rejected_same_read_skips_handler_inline(_Config) ->
    rejected_same_read_probe(inline).

rejected_same_read_probe(Mode) ->
    Test = self(),
    Handler = fun(Conn, Id, _M, Path, _Hs) ->
        Test ! {handler_invoked, Path},
        h1:respond(Conn, Id, 200, [], <<"should_not_run">>)
    end,
    {ok, Ref} = h1:start_server(0, #{transport => tcp,
                                     handler => Handler,
                                     handler_mode => Mode,
                                     max_body_size => 64,
                                     max_header_block_size => 128,
                                     early_response_drain => 0,
                                     acceptors => 1}),
    Port = h1:server_port(Ref),
    try
        Cases = [
            %% Content-Length body exceeding max_body_size in same read -> 413
            {<<"/cl_big">>, 413,
             <<"POST /cl_big HTTP/1.1\r\nhost: x\r\ncontent-length: 200\r\n\r\n",
               (binary:copy(<<"x">>, 200))/binary>>},
            %% Single oversized chunk in same read -> 413
            {<<"/chunk_big">>, 413,
             <<"POST /chunk_big HTTP/1.1\r\nhost: x\r\ntransfer-encoding: chunked\r\n\r\n"
               "50\r\n", (binary:copy(<<"y">>, 80))/binary, "\r\n0\r\n\r\n">>},
            %% Two chunks totaling > 64 bytes in same read -> 413
            {<<"/chunk_two">>, 413,
             <<"POST /chunk_two HTTP/1.1\r\nhost: x\r\ntransfer-encoding: chunked\r\n\r\n"
               "28\r\n", (binary:copy(<<"a">>, 40))/binary, "\r\n"
               "28\r\n", (binary:copy(<<"b">>, 40))/binary, "\r\n0\r\n\r\n">>},
            %% Malformed chunk size in same read -> 400
            {<<"/bad_chunk">>, 400,
             <<"POST /bad_chunk HTTP/1.1\r\nhost: x\r\ntransfer-encoding: chunked\r\n\r\n"
               "zz\r\n">>},
            %% Forbidden trailer in same read -> 400
            {<<"/bad_tr">>, 400,
             <<"POST /bad_tr HTTP/1.1\r\nhost: x\r\ntransfer-encoding: chunked\r\n\r\n"
               "1\r\na\r\n0\r\nhost: evil\r\n\r\n">>},
            %% Oversized trailer block in same read -> 431
            {<<"/big_tr">>, 431,
             <<"POST /big_tr HTTP/1.1\r\nhost: x\r\ntransfer-encoding: chunked\r\n\r\n"
               "1\r\na\r\n0\r\nx-big: ", (binary:copy(<<"t">>, 150))/binary, "\r\n\r\n">>}
        ],
        lists:foreach(fun({Label, ExpectedStatus, Wire}) ->
            Sock = connect_tcp(Port),
            ok = gen_tcp:send(Sock, Wire),
            {closed, RawResp} = recv_all(Sock),
            gen_tcp:close(Sock),
            StatusBin = integer_to_binary(ExpectedStatus),
            Prefix = <<"HTTP/1.1 ", StatusBin/binary, " ">>,
            ?assertMatch({Label, {0, _}}, {Label, binary:match(RawResp, Prefix)}),
            ?assertNotEqual(nomatch, binary:match(RawResp, <<"connection: close\r\n">>)),
            receive
                {handler_invoked, Path} ->
                    ct:fail({handler_invoked_on_rejected_request, Mode, Label, Path})
            after 150 ->
                ok
            end
        end, Cases)
    after
        h1:stop_server(Ref)
    end.

rejected_pipelined_second_request_skips_handler_spawn(_Config) ->
    rejected_pipelined_second_probe(spawn).

rejected_pipelined_second_request_skips_handler_inline(_Config) ->
    rejected_pipelined_second_probe(inline).

rejected_pipelined_second_probe(Mode) ->
    Test = self(),
    Handler = fun(Conn, Id, _M, Path, _Hs) ->
        Test ! {ran, Path},
        h1:respond(Conn, Id, 200, [], Path)
    end,
    {ok, Ref} = h1:start_server(0, #{transport => tcp,
                                     handler => Handler,
                                     handler_mode => Mode,
                                     max_body_size => 32,
                                     early_response_drain => 0,
                                     acceptors => 1}),
    try
        Sock = connect_tcp(h1:server_port(Ref)),
        Req1 = req(<<"/first">>),
        Req2 = <<"POST /second HTTP/1.1\r\nhost: x\r\ncontent-length: 100\r\n\r\n",
                 (binary:copy(<<"z">>, 100))/binary>>,
        ok = gen_tcp:send(Sock, [Req1, Req2]),
        {closed, Raw} = recv_all(Sock),
        Exp1 = resp(<<"/first">>),
        Exp1Len = byte_size(Exp1),
        ?assertMatch(<<Exp1:Exp1Len/binary, "HTTP/1.1 413 ", _/binary>>, Raw),
        receive {ran, <<"/first">>} -> ok after 5000 -> ct:fail(first_not_run) end,
        receive {ran, <<"/second">>} -> ct:fail({rejected_second_ran, Mode})
        after 200 -> ok
        end,
        gen_tcp:close(Sock)
    after
        h1:stop_server(Ref)
    end.

%% Mid-body max_body_size breach on packet #2 sends 413 AND delivers
%% `{stream_reset, Id, body_too_large}' immediately to a direct inline handler
%% so it unblocks without hanging for the lingering close timeout.
rejected_second_read_resets_inline_handler(_Config) ->
    Test = self(),
    Handler = fun(Conn, Id, _M, _P, _Hs) ->
        Test ! {srv_pid, self()},
        receive
            {h1, Conn, {data, Id, <<"part1">>, false}} ->
                Test ! got_part1,
                receive
                    {h1, Conn, {stream_reset, Id, Reason}} ->
                        Test ! {inline_reset, Reason}
                after 3000 ->
                    Test ! inline_reset_timeout
                end
        after 3000 ->
            Test ! no_part1
        end
    end,
    {ok, Ref} = h1:start_server(0, #{transport => tcp,
                                     handler => Handler,
                                     handler_mode => inline,
                                     max_body_size => 64,
                                     early_response_drain => {infinity, 10000},
                                     acceptors => 1}),
    try
        Sock = connect_tcp(h1:server_port(Ref)),
        ok = gen_tcp:send(Sock,
            <<"POST /two_reads HTTP/1.1\r\nhost: x\r\ncontent-length: 100\r\n\r\npart1">>),
        SrvPid = receive {srv_pid, P} -> P after 5000 -> ct:fail(no_srv) end,
        MRef = erlang:monitor(process, SrvPid),
        receive got_part1 -> ok after 5000 -> ct:fail(no_part1) end,
        %% Packet #2 breaches max_body_size (5 + 95 = 100 > 64)
        ok = gen_tcp:send(Sock, binary:copy(<<"x">>, 95)),
        receive
            {inline_reset, Reason} -> ?assertEqual(body_too_large, Reason)
        after 3000 ->
            ct:fail(inline_handler_did_not_unblock)
        end,
        {closed, Raw} = recv_all(Sock),
        ?assertMatch({0, _}, binary:match(Raw, <<"HTTP/1.1 413 ">>)),
        gen_tcp:close(Sock),
        receive {'DOWN', MRef, process, SrvPid, _} -> ok
        after 3000 -> ct:fail(srv_orphaned)
        end
    after
        h1:stop_server(Ref)
    end.

%% ----------------------------------------------------------------------------
%% Finding 2 regressions: direct inline handler lifecycle & serve_socket cleanup
%% ----------------------------------------------------------------------------

inline_direct_peer_disconnect_resets_and_exits(_Config) ->
    Test = self(),
    Handler = fun(Conn, Id, _M, _P, _Hs) ->
        Test ! {srv_pid, self()},
        receive
            {h1, Conn, {data, Id, <<"head">>, false}} ->
                Test ! ready_for_disconnect,
                receive
                    {h1, Conn, {stream_reset, Id, Reason}} ->
                        Test ! {reset_reason, Reason}
                after 3000 ->
                    Test ! inline_blocked
                end
        after 3000 ->
            Test ! no_first_chunk
        end
    end,
    {ok, Ref} = h1:start_server(0, #{transport => tcp,
                                     handler => Handler,
                                     handler_mode => inline,
                                     acceptors => 1}),
    try
        Sock = connect_tcp(h1:server_port(Ref)),
        ok = gen_tcp:send(Sock,
            <<"POST /upload HTTP/1.1\r\nhost: x\r\ncontent-length: 10000\r\n\r\nhead">>),
        SrvPid = receive {srv_pid, P} -> P after 5000 -> ct:fail(no_srv) end,
        MRef = erlang:monitor(process, SrvPid),
        receive ready_for_disconnect -> ok after 5000 -> ct:fail(not_ready) end,
        ok = gen_tcp:close(Sock),
        receive
            {reset_reason, R} -> ?assertEqual(peer_closed, R);
            Other -> ct:fail({unexpected, Other})
        after 3000 ->
            ct:fail(no_reset_on_disconnect)
        end,
        receive {'DOWN', MRef, process, SrvPid, _} -> ok
        after 3000 -> ct:fail(srv_orphaned_after_disconnect)
        end
    after
        h1:stop_server(Ref)
    end.

inline_direct_request_timeout_resets_and_exits(_Config) ->
    Test = self(),
    Handler = fun(Conn, Id, _M, _P, _Hs) ->
        Test ! {srv_pid, self()},
        receive
            {h1, Conn, {data, Id, <<"slow">>, false}} ->
                receive
                    {h1, Conn, {stream_reset, Id, Reason}} ->
                        Test ! {reset_reason, Reason}
                after 3000 ->
                    Test ! inline_blocked
                end
        after 3000 ->
            Test ! no_first_chunk
        end
    end,
    {ok, Ref} = h1:start_server(0, #{transport => tcp,
                                     handler => Handler,
                                     handler_mode => inline,
                                     request_timeout => 250,
                                     acceptors => 1}),
    try
        Sock = connect_tcp(h1:server_port(Ref)),
        ok = gen_tcp:send(Sock,
            <<"POST /slow HTTP/1.1\r\nhost: x\r\ncontent-length: 10000\r\n\r\nslow">>),
        SrvPid = receive {srv_pid, P} -> P after 5000 -> ct:fail(no_srv) end,
        MRef = erlang:monitor(process, SrvPid),
        receive
            {reset_reason, R} -> ?assertEqual(request_timeout, R);
            Other -> ct:fail({unexpected, Other})
        after 3000 ->
            ct:fail(no_reset_on_timeout)
        end,
        ?assertEqual({error, closed}, gen_tcp:recv(Sock, 0, 3000)),
        receive {'DOWN', MRef, process, SrvPid, _} -> ok
        after 3000 -> ct:fail(srv_orphaned_after_timeout)
        end,
        gen_tcp:close(Sock)
    after
        h1:stop_server(Ref)
    end.

inline_direct_stop_server_resets_and_exits(_Config) ->
    Test = self(),
    Handler = fun(Conn, Id, _M, _P, _Hs) ->
        Test ! {srv_pid, self()},
        receive
            {h1, Conn, {data, Id, <<"hold">>, false}} ->
                Test ! ready_for_stop,
                receive
                    {h1, Conn, {stream_reset, Id, Reason}} ->
                        Test ! {reset_reason, Reason}
                after 3000 ->
                    Test ! inline_blocked
                end
        after 3000 ->
            Test ! no_first_chunk
        end
    end,
    {ok, Ref} = h1:start_server(0, #{transport => tcp,
                                     handler => Handler,
                                     handler_mode => inline,
                                     acceptors => 1}),
    Sock = connect_tcp(h1:server_port(Ref)),
    try
        ok = gen_tcp:send(Sock,
            <<"POST /hold HTTP/1.1\r\nhost: x\r\ncontent-length: 10000\r\n\r\nhold">>),
        SrvPid = receive {srv_pid, P} -> P after 5000 -> ct:fail(no_srv) end,
        MRef = erlang:monitor(process, SrvPid),
        receive ready_for_stop -> ok after 5000 -> ct:fail(not_ready) end,
        ok = h1:stop_server(Ref),
        receive
            {reset_reason, R} -> ?assertEqual(normal, R);
            Other -> ct:fail({unexpected, Other})
        after 3000 ->
            ct:fail(no_reset_on_stop_server)
        end,
        ?assertEqual({error, closed}, gen_tcp:recv(Sock, 0, 3000)),
        receive {'DOWN', MRef, process, SrvPid, _} -> ok
        after 3000 -> ct:fail(srv_orphaned_after_stop)
        end
    after
        gen_tcp:close(Sock),
        h1:stop_server(Ref)
    end.

%% With h1:serve_socket/2 in direct inline mode, killing the caller must:
%% (a) deliver `{stream_reset, Id, caller_down}' to an inline handler waiting
%%     for body chunks and close the socket cleanly;
%% (b) close the socket immediately even while an inline handler is busy and
%%     has not yet returned or polled its mailbox.
inline_direct_serve_socket_caller_death_closes_immediately(_Config) ->
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {packet, raw},
                                 {reuseaddr, true}]),
    {ok, {_, Port}} = inet:sockname(L),
    Test = self(),
    try
        %% Subcase (a): direct inline handler blocked reading body chunks.
        Sock1 = connect_tcp(Port),
        Owner1 = spawn(fun() ->
            {ok, Accepted} = gen_tcp:accept(L, 5000),
            Handler = fun(Conn, Id, _M, _P, _Hs) ->
                receive
                    {h1, Conn, {data, Id, <<"p1">>, false}} ->
                        Test ! waiting_body,
                        receive
                            {h1, Conn, {stream_reset, Id, Reason}} ->
                                Test ! {caller_reset, Reason}
                        after 3000 ->
                            Test ! caller_reset_timeout
                        end
                after 3000 ->
                    Test ! no_p1
                end
            end,
            {ok, SrvPid} = h1:serve_socket(Accepted, #{handler => Handler,
                                                       handler_mode => inline}),
            Test ! {srv1, SrvPid},
            receive stop -> ok end
        end),
        Srv1 = receive {srv1, P1} -> P1 after 5000 -> ct:fail(no_srv1) end,
        MRef1 = erlang:monitor(process, Srv1),
        ok = gen_tcp:send(Sock1,
            <<"POST /u HTTP/1.1\r\nhost: x\r\ncontent-length: 10000\r\n\r\np1">>),
        receive waiting_body -> ok after 5000 -> ct:fail(not_waiting) end,
        exit(Owner1, kill),
        ?assertEqual({error, closed}, gen_tcp:recv(Sock1, 0, 2000)),
        receive
            {caller_reset, R} -> ?assertEqual(caller_down, R);
            Other -> ct:fail({unexpected_subcase_a, Other})
        after 3000 ->
            ct:fail(no_caller_reset)
        end,
        receive {'DOWN', MRef1, process, Srv1, _} -> ok
        after 3000 -> ct:fail(srv1_orphaned)
        end,
        gen_tcp:close(Sock1),

        %% Subcase (b): direct inline handler blocked in application work (not
        %% reading its mailbox) — socket MUST close immediately on caller death,
        %% before the handler ever returns.
        Sock2 = connect_tcp(Port),
        Owner2 = spawn(fun() ->
            {ok, Accepted} = gen_tcp:accept(L, 5000),
            Handler = fun(_Conn, _Id, _M, _P, _Hs) ->
                Test ! {handler_stuck, self()},
                receive release_handler -> ok end
            end,
            {ok, SrvPid} = h1:serve_socket(Accepted, #{handler => Handler,
                                                       handler_mode => inline}),
            Test ! {srv2, SrvPid},
            receive stop -> ok end
        end),
        Srv2 = receive {srv2, P2} -> P2 after 5000 -> ct:fail(no_srv2) end,
        MRef2 = erlang:monitor(process, Srv2),
        ok = gen_tcp:send(Sock2, req(<<"/busy">>)),
        HandlerPid = receive {handler_stuck, HP} -> HP after 5000 -> ct:fail(not_stuck) end,
        exit(Owner2, kill),
        %% Socket must close immediately while the handler is still blocked!
        ?assertEqual({error, closed}, gen_tcp:recv(Sock2, 0, 2000)),
        %% Release the handler and verify h1_server then exits cleanly.
        HandlerPid ! release_handler,
        receive {'DOWN', MRef2, process, Srv2, _} -> ok
        after 3000 -> ct:fail(srv2_orphaned)
        end,
        gen_tcp:close(Sock2)
    after
        gen_tcp:close(L)
    end.

%% Once a direct inline handler under serve_socket/2 hands a CONNECT socket
%% off to a tunnel process, caller death must NOT close the handed-off tunnel.
inline_direct_serve_socket_handover_survives_caller_death(_Config) ->
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {packet, raw},
                                 {reuseaddr, true}]),
    {ok, {_, Port}} = inet:sockname(L),
    Test = self(),
    try
        Sock = connect_tcp(Port),
        TunnelPid = spawn_link(fun() ->
            receive
                {take_tunnel, TSock, Buf} ->
                    Test ! {tunnel_ready, Buf},
                    {ok, Data} = gen_tcp:recv(TSock, 4, 5000),
                    ok = gen_tcp:send(TSock, <<"echo:", Data/binary>>),
                    gen_tcp:close(TSock)
            end
        end),
        Owner = spawn(fun() ->
            {ok, Accepted} = gen_tcp:accept(L, 5000),
            Handler = fun(Conn, Id, <<"CONNECT">>, _Auth, _Hs) ->
                {ok, gen_tcp, TSock, Buf} = h1:accept_connect(Conn, Id, []),
                ok = gen_tcp:controlling_process(TSock, TunnelPid),
                TunnelPid ! {take_tunnel, TSock, Buf},
                ok
            end,
            {ok, SrvPid} = h1:serve_socket(Accepted, #{handler => Handler,
                                                       handler_mode => inline}),
            Test ! {srv_handover, SrvPid},
            receive stop -> ok end
        end),
        SrvPid = receive {srv_handover, P} -> P after 5000 -> ct:fail(no_srv) end,
        MRef = erlang:monitor(process, SrvPid),
        ok = gen_tcp:send(Sock, <<"CONNECT h:443 HTTP/1.1\r\nhost: h:443\r\n\r\nhi">>),
        ExpHead = <<"HTTP/1.1 200 Connection Established\r\n\r\n">>,
        ?assertEqual(ExpHead, recv_exact(Sock, byte_size(ExpHead))),
        receive {tunnel_ready, <<"hi">>} -> ok after 5000 -> ct:fail(no_tunnel) end,
        receive {'DOWN', MRef, process, SrvPid, _} -> ok
        after 3000 -> ct:fail(srv_did_not_exit)
        end,
        %% Kill the serve_socket caller AFTER handover: tunnel must stay open.
        exit(Owner, kill),
        timer:sleep(50),
        ok = gen_tcp:send(Sock, <<"ping">>),
        ?assertEqual(<<"echo:ping">>, recv_exact(Sock, 9)),
        gen_tcp:close(Sock)
    after
        gen_tcp:close(L)
    end.

%% Even if a direct inline handler mistakenly drains `{closed, _}' and
%% `{'EXIT', Conn, _}' from its mailbox before returning, h1_server must still
%% detect that Conn is dead and exit rather than blocking forever.
inline_direct_swallowed_closed_does_not_orphan(_Config) ->
    Test = self(),
    Handler = fun(Conn, Id, _M, _P, _Hs) ->
        Test ! {srv_pid, self()},
        receive {h1, Conn, {data, Id, <<"x">>, false}} -> ok end,
        Test ! ready,
        %% Intentionally swallow reset, closed, and EXIT messages.
        receive {h1, Conn, {stream_reset, Id, peer_closed}} -> ok after 3000 -> ct:fail(no_reset) end,
        receive {h1, Conn, {closed, _}} -> ok after 3000 -> ok end,
        receive {'EXIT', Conn, _} -> ok after 3000 -> ok end,
        drain_all_from(Conn),
        ok
    end,
    {ok, Ref} = h1:start_server(0, #{transport => tcp,
                                     handler => Handler,
                                     handler_mode => inline,
                                     acceptors => 1}),
    try
        Sock = connect_tcp(h1:server_port(Ref)),
        ok = gen_tcp:send(Sock,
            <<"POST /s HTTP/1.1\r\nhost: x\r\ncontent-length: 100\r\n\r\nx">>),
        SrvPid = receive {srv_pid, P} -> P after 5000 -> ct:fail(no_srv) end,
        MRef = erlang:monitor(process, SrvPid),
        receive ready -> ok after 5000 -> ct:fail(not_ready) end,
        ok = gen_tcp:close(Sock),
        receive {'DOWN', MRef, process, SrvPid, _} -> ok
        after 3000 -> ct:fail(srv_orphaned_after_swallow)
        end
    after
        h1:stop_server(Ref)
    end.

inline_direct_accept_upgrade(_Config) ->
    Handler = fun(Conn, Id, <<"GET">>, <<"/ws">>, _Hs, _Info) ->
        {ok, Sock, Buf} = h1:accept_upgrade(Conn, Id, []),
        ok = gen_tcp:send(Sock, <<"up:", Buf/binary>>),
        gen_tcp:close(Sock)
    end,
    {ok, Ref} = h1:start_server(0, #{transport => tcp,
                                     handler => Handler,
                                     handler_mode => inline,
                                     acceptors => 1}),
    try
        Sock = connect_tcp(h1:server_port(Ref)),
        ok = gen_tcp:send(Sock,
            <<"GET /ws HTTP/1.1\r\nhost: x\r\nconnection: upgrade\r\n"
              "upgrade: demo\r\n\r\npayload">>),
        {closed, Raw} = recv_all(Sock),
        ?assertMatch({0, _}, binary:match(Raw, <<"HTTP/1.1 101 Switching Protocols\r\n">>)),
        ?assertNotEqual(nomatch, binary:match(Raw, <<"\r\n\r\nup:payload">>)),
        gen_tcp:close(Sock)
    after
        h1:stop_server(Ref)
    end.

%% Raw-socket verification for Finding 3: a 30-byte folded header block split
%% across TCP segments with a pause between them succeeds at limit=30 and
%% returns 431 (without running the handler) at limit=29.
raw_socket_obs_fold_split_at_exact_limit(_Config) ->
    Test = self(),
    Handler = fun(Conn, Id, _M, _P, Headers) ->
        Val = proplists:get_value(<<"x-test">>, Headers, <<>>),
        Test ! {obs_ran, Val},
        h1:respond(Conn, Id, 200, [], Val)
    end,
    ReqLine = <<"GET / HTTP/1.1\r\n">>,
    HdrBlock = <<"Host: a\r\nX-Test: foo\r\n bar\r\n\r\n">>,
    ?assertEqual(30, byte_size(HdrBlock)),
    Wire = <<ReqLine/binary, HdrBlock/binary>>,
    ReqLen = byte_size(ReqLine),
    {ok, Ref30} = h1:start_server(0, #{transport => tcp,
                                       handler => Handler,
                                       max_header_block_size => 30,
                                       acceptors => 1}),
    try
        lists:foreach(fun(HdrOffset) ->
            K = ReqLen + HdrOffset,
            <<Part1:K/binary, Part2/binary>> = Wire,
            Sock = connect_tcp(h1:server_port(Ref30)),
            ok = gen_tcp:send(Sock, Part1),
            timer:sleep(25),
            ok = gen_tcp:send(Sock, Part2),
            Exp = resp(<<"foo bar">>),
            ?assertEqual(Exp, recv_exact(Sock, byte_size(Exp))),
            receive {obs_ran, <<"foo bar">>} -> ok after 3000 -> ct:fail(no_ran) end,
            gen_tcp:close(Sock)
        end, [22, 23, 25, 27, 28, 29])
    after
        h1:stop_server(Ref30)
    end,
    {ok, Ref29} = h1:start_server(0, #{transport => tcp,
                                       handler => Handler,
                                       max_header_block_size => 29,
                                       early_response_drain => 0,
                                       acceptors => 1}),
    try
        K = ReqLen + 25,
        <<Part1:K/binary, Part2/binary>> = Wire,
        Sock = connect_tcp(h1:server_port(Ref29)),
        ok = gen_tcp:send(Sock, Part1),
        timer:sleep(25),
        ok = gen_tcp:send(Sock, Part2),
        {closed, Raw} = recv_all(Sock),
        ?assertMatch({0, _}, binary:match(Raw, <<"HTTP/1.1 431 ">>)),
        receive {obs_ran, _} -> ct:fail(handler_ran_on_431) after 150 -> ok end,
        gen_tcp:close(Sock)
    after
        h1:stop_server(Ref29)
    end.

drain_all_from(Conn) ->
    receive
        {h1, Conn, _} -> drain_all_from(Conn);
        {'EXIT', Conn, _} -> drain_all_from(Conn)
    after 20 ->
        ok
    end.

%% ----------------------------------------------------------------------------
%% Helpers
%% ----------------------------------------------------------------------------

read_inline_body(Conn, Id, BodyAcc, TrAcc) ->
    receive
        {h1, Conn, {data, Id, Chunk, true}} ->
            {iolist_to_binary(lists:reverse([Chunk | BodyAcc])), TrAcc};
        {h1, Conn, {data, Id, Chunk, false}} ->
            read_inline_body(Conn, Id, [Chunk | BodyAcc], TrAcc);
        {h1, Conn, {trailers, Id, T}} ->
            {iolist_to_binary(lists:reverse(BodyAcc)), T}
    after 5000 ->
        ct:fail(inline_body_timeout)
    end.

read_stream_body(Id, BodyAcc, TrAcc) ->
    receive
        {h1_stream, Id, {data, Chunk, true}} ->
            {iolist_to_binary(lists:reverse([Chunk | BodyAcc])), TrAcc};
        {h1_stream, Id, {data, Chunk, false}} ->
            read_stream_body(Id, [Chunk | BodyAcc], TrAcc);
        {h1_stream, Id, {trailers, T}} ->
            {iolist_to_binary(lists:reverse(BodyAcc)), T}
    after 5000 ->
        ct:fail(stream_body_timeout)
    end.

consume_inline(Conn, Id, Count) ->
    receive
        {h1, Conn, {data, Id, Chunk, Fin}} ->
            _ = h1:consume(Conn, Id, byte_size(Chunk)),
            Count1 = Count + byte_size(Chunk),
            case Fin of
                true  -> Count1;
                false -> consume_inline(Conn, Id, Count1)
            end
    after 5000 ->
        ct:fail(consume_timeout)
    end.

send_pieces(Sock, Bin) when byte_size(Bin) > 65536 ->
    <<P:65536/binary, Rest/binary>> = Bin,
    case gen_tcp:send(Sock, P) of
        ok -> send_pieces(Sock, Rest);
        Err -> Err
    end;
send_pieces(Sock, Bin) ->
    gen_tcp:send(Sock, Bin).

connect_tcp(Port) ->
    {ok, S} = gen_tcp:connect("127.0.0.1", Port,
                              [binary, {active, false}, {packet, raw}]),
    S.

req(Path) ->
    [<<"GET ">>, Path, <<" HTTP/1.1\r\nhost: x\r\n\r\n">>].

resp(Body) ->
    Len = integer_to_binary(byte_size(Body)),
    <<"HTTP/1.1 200 OK\r\ncontent-length: ", Len/binary, "\r\n\r\n", Body/binary>>.

recv_exact(Sock, N) ->
    {ok, Bin} = gen_tcp:recv(Sock, N, 5000),
    Bin.

recv_exact_ssl(Sock, N) ->
    {ok, Bin} = ssl:recv(Sock, N, 5000),
    Bin.

recv_all(Sock) ->
    recv_all(Sock, <<>>).

recv_all(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 3000) of
        {ok, D} -> recv_all(Sock, <<Acc/binary, D/binary>>);
        {error, closed} -> {closed, Acc};
        {error, R} -> {R, Acc}
    end.

pem_to_der(File) ->
    {ok, Pem} = file:read_file(File),
    [{'Certificate', Der, not_encrypted} | _] = public_key:pem_decode(Pem),
    Der.

make_ca_signed_certs(PrivDir) ->
    F = fun(Name) -> filename:join(PrivDir, Name) end,
    CAKey = F("ca-key.pem"), CAPem = F("ca.pem"),
    SrvKey = F("srv-key.pem"), SrvPem = F("srv.pem"), SrvCsr = F("srv.csr"),
    CliKey = F("cli-key.pem"), CliPem = F("cli.pem"), CliCsr = F("cli.csr"),
    Run = fun(Fmt, Args) ->
        _ = os:cmd(lists:flatten(io_lib:format(Fmt ++ " 2>/dev/null", Args)))
    end,
    Run("openssl req -x509 -newkey rsa:2048 -keyout ~s -out ~s -days 1 "
        "-nodes -subj '/CN=h1-test-ca'", [CAKey, CAPem]),
    Sign = fun(Key, Csr, Pem, CN) ->
        Run("openssl req -newkey rsa:2048 -keyout ~s -out ~s -nodes "
            "-subj '/CN=~s'", [Key, Csr, CN]),
        Run("openssl x509 -req -in ~s -CA ~s -CAkey ~s -CAcreateserial "
            "-out ~s -days 1", [Csr, CAPem, CAKey, Pem])
    end,
    Sign(SrvKey, SrvCsr, SrvPem, "localhost"),
    Sign(CliKey, CliCsr, CliPem, "h1-test-client"),
    #{ca => pem_to_der(CAPem), cert => SrvPem, key => SrvKey,
      client_cert => CliPem, client_key => CliKey}.
