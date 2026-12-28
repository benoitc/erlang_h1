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
    cancelled_queued_pipelined_request_not_run_inline/1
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
            cancelled_queued_pipelined_request_not_run_inline],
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
