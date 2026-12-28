%% Copyright (c) 2026 Benoit Chesneau.
%% SPDX-License-Identifier: Apache-2.0
%%
%%% @doc `h1:connection_info/1': transport, TLS version, ALPN and the SNI
%%% host name, read from a request handler (server), a client connection
%%% or a socket that was handed over.
-module(h1_connection_info_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1]).

-export([tls_with_sni/1,
         tls_without_sni/1,
         cleartext/1,
         socket_after_accept_upgrade/1,
         cleartext_socket/1,
         client_connection/1,
         after_close/1,
         client_ipv4_literal/1,
         client_ipv6_literal/1,
         client_ipv6_literal_tcp/1,
         client_explicit_sni/1]).

all() ->
    case os:find_executable("openssl") of
        false -> {skip, no_openssl};
        _ -> [tls_with_sni, tls_without_sni, cleartext,
              socket_after_accept_upgrade, cleartext_socket,
              client_connection, after_close,
              client_ipv4_literal, client_ipv6_literal,
              client_ipv6_literal_tcp, client_explicit_sni]
    end.

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(ssl),
    {ok, _} = application:ensure_all_started(h1),
    %% ssl caches PEM files by name and other suites write certificates
    %% under the same names in the shared priv_dir: keep ours apart.
    Dir = filename:join(?config(priv_dir, Config), "h1_connection_info"),
    ok = filelib:ensure_path(Dir),
    [{certs, make_cert(Dir)} | Config].

end_per_suite(_Config) ->
    ok.

%% ----------------------------------------------------------------------------
%% Tests
%% ----------------------------------------------------------------------------

%% The handler sees the name the client sent in SNI, the TLS version and
%% the protocol ALPN selected.
tls_with_sni(Config) ->
    Ref = start_tls_server(Config, report_handler(self())),
    try
        Sock = tls_connect(Ref, [{server_name_indication, "h1.example"},
                                 {alpn_advertised_protocols, [<<"http/1.1">>]}]),
        ok = ssl:send(Sock, get_request()),
        {ok, Info} = receive_info(),
        ?assertMatch(#{transport := ssl,
                       tls_version := _,
                       alpn := <<"http/1.1">>,
                       sni_hostname := "h1.example"}, Info),
        ?assertEqual(ssl:connection_information(Sock, [protocol]),
                     {ok, [{protocol, maps:get(tls_version, Info)}]}),
        _ = ssl:close(Sock)
    after
        h1:stop_server(Ref)
    end.

%% A client connecting to an IP literal sends no SNI, and offers no ALPN:
%% neither key is present.
tls_without_sni(Config) ->
    Ref = start_tls_server(Config, report_handler(self())),
    try
        Sock = tls_connect(Ref, []),
        ok = ssl:send(Sock, get_request()),
        {ok, Info} = receive_info(),
        ?assertMatch(#{transport := ssl, tls_version := _}, Info),
        ?assertNot(maps:is_key(sni_hostname, Info)),
        ?assertNot(maps:is_key(alpn, Info)),
        _ = ssl:close(Sock)
    after
        h1:stop_server(Ref)
    end.

cleartext(_Config) ->
    {ok, Ref} = h1:start_server(0, #{handler => report_handler(self()),
                                     acceptors => 1}),
    try
        {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, h1:server_port(Ref),
                                     [binary, {active, false}], 5000),
        ok = gen_tcp:send(Sock, get_request()),
        ?assertEqual({ok, #{transport => tcp}}, receive_info()),
        _ = gen_tcp:close(Sock)
    after
        h1:stop_server(Ref)
    end.

%% Once accept_upgrade/3 has handed the socket over, the connection
%% answers `{error, closed}' and the socket gives what the connection
%% gave before.
socket_after_accept_upgrade(Config) ->
    Test = self(),
    Handler = fun(Conn, StreamId, _Method, _Path, _Headers) ->
        Before = h1:connection_info(Conn),
        {ok, Sock, _Buf} = h1:accept_upgrade(Conn, StreamId, []),
        Test ! {info, Before, h1:connection_info(Conn),
                h1:connection_info(Sock)},
        receive done -> ok after 5000 -> ok end
    end,
    Ref = start_tls_server(Config, Handler),
    try
        Sock = tls_connect(Ref, [{server_name_indication, "h1.example"}]),
        ok = ssl:send(Sock, <<"GET / HTTP/1.1\r\nhost: h1.example\r\n"
                              "connection: upgrade\r\nupgrade: test\r\n\r\n">>),
        receive
            {info, Before, FromConn, FromSocket} ->
                ?assertMatch({ok, #{sni_hostname := "h1.example"}}, Before),
                ?assertEqual({error, closed}, FromConn),
                ?assertEqual(Before, FromSocket)
        after 5000 -> error(timeout)
        end,
        _ = ssl:close(Sock)
    after
        h1:stop_server(Ref)
    end.

cleartext_socket(_Config) ->
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}]),
    {ok, Port} = inet:port(L),
    {ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary], 5000),
    ?assertEqual({ok, #{transport => tcp}}, h1:connection_info(Sock)),
    _ = gen_tcp:close(Sock),
    _ = gen_tcp:close(L).

%% A client connection answers too: the TLS version and ALPN it agreed
%% on, and no `sni_hostname' (that is the name it sent, not one it got).
%% The socket form gives the same answer.
client_connection(Config) ->
    Ref = start_tls_server(Config, report_handler(self())),
    try
        {ok, Conn} = h1:connect("localhost", h1:server_port(Ref),
                                #{transport => ssl,
                                  ssl_opts => [{verify, verify_none}]}),
        {ok, Info} = h1:connection_info(Conn),
        ?assertMatch(#{transport := ssl, tls_version := _,
                       alpn := <<"http/1.1">>}, Info),
        ?assertNot(maps:is_key(sni_hostname, Info)),
        %% The server got the client's SNI.
        {ok, _} = h1:request(Conn, <<"GET">>, <<"/">>, []),
        ?assertMatch({ok, #{sni_hostname := "localhost"}}, receive_info()),
        h1:close(Conn)
    after
        h1:stop_server(Ref)
    end.

%% After the connection process is gone, `{error, closed}'.
after_close(_Config) ->
    {ok, Ref} = h1:start_server(0, #{handler => report_handler(self()),
                                     acceptors => 1}),
    try
        {ok, Conn} = h1:connect("127.0.0.1", h1:server_port(Ref), #{}),
        ?assertEqual({ok, #{transport => tcp}}, h1:connection_info(Conn)),
        MRef = erlang:monitor(process, Conn),
        h1:close(Conn),
        receive {'DOWN', MRef, process, Conn, _} -> ok
        after 5000 -> error(timeout)
        end,
        ?assertEqual({error, closed}, h1:connection_info(Conn))
    after
        h1:stop_server(Ref)
    end.

%% An IP literal is never sent as the TLS server name (RFC 6066 §3), and
%% the default Host header carries it with the port (RFC 9110 §7.2).
client_ipv4_literal(Config) ->
    Ref = start_tls_server(Config, host_handler(self())),
    try
        {Info, Host} = client_get("127.0.0.1", Ref, ssl, []),
        ?assertMatch(#{transport := ssl}, Info),
        ?assertNot(maps:is_key(sni_hostname, Info)),
        ?assertEqual(host_port(<<"127.0.0.1">>, Ref), Host)
    after
        h1:stop_server(Ref)
    end.

%% An IPv6 literal connects over TLS, sends no server name, and goes in
%% brackets in the default Host header (RFC 9110 §7.2).
client_ipv6_literal(Config) ->
    #{cert := Cert, key := Key} = ?config(certs, Config),
    with_ipv6(fun() ->
        {ok, Ref} = h1:start_server(0, #{transport => ssl, ip => {0,0,0,0,0,0,0,1},
                                         cert => Cert, key => Key,
                                         handler => host_handler(self()),
                                         acceptors => 1}),
        try
            {Info, Host} = client_get("::1", Ref, ssl, []),
            ?assertNot(maps:is_key(sni_hostname, Info)),
            ?assertEqual(host_port(<<"[::1]">>, Ref), Host)
        after
            h1:stop_server(Ref)
        end
    end).

client_ipv6_literal_tcp(_Config) ->
    with_ipv6(fun() ->
        {ok, Ref} = h1:start_server(0, #{ip => {0,0,0,0,0,0,0,1},
                                         handler => host_handler(self()),
                                         acceptors => 1}),
        try
            {Info, Host} = client_get("::1", Ref, tcp, []),
            ?assertEqual(#{transport => tcp}, Info),
            ?assertEqual(host_port(<<"[::1]">>, Ref), Host)
        after
            h1:stop_server(Ref)
        end
    end).

%% A server name the caller sets in ssl_opts is sent as is.
client_explicit_sni(Config) ->
    Ref = start_tls_server(Config, host_handler(self())),
    try
        {Info, _Host} = client_get("127.0.0.1", Ref, ssl,
                                   [{server_name_indication, "h1.example"}]),
        ?assertMatch(#{sni_hostname := "h1.example"}, Info)
    after
        h1:stop_server(Ref)
    end.

%% ----------------------------------------------------------------------------
%% Helpers
%% ----------------------------------------------------------------------------

report_handler(Test) ->
    fun(Conn, StreamId, _Method, _Path, _Headers) ->
        Test ! {info, h1:connection_info(Conn)},
        h1:respond(Conn, StreamId, 200, [], <<"ok">>)
    end.

host_handler(Test) ->
    fun(Conn, StreamId, _Method, _Path, Headers) ->
        {ok, Info} = h1:connection_info(Conn),
        Test ! {info, {Info, proplists:get_value(<<"host">>, Headers)}},
        h1:respond(Conn, StreamId, 200, [], <<"ok">>)
    end.

client_get(Host, Ref, Transport, SslOpts) ->
    Opts = case Transport of
        ssl -> #{transport => ssl, ssl_opts => [{verify, verify_none} | SslOpts]};
        tcp -> #{}
    end,
    {ok, Conn} = h1:connect(Host, h1:server_port(Ref), Opts),
    try
        {ok, _} = h1:request(Conn, <<"GET">>, <<"/">>, []),
        receive_info()
    after
        h1:close(Conn)
    end.

host_port(Name, Ref) ->
    <<Name/binary, ":", (integer_to_binary(h1:server_port(Ref)))/binary>>.

with_ipv6(Fun) ->
    case gen_tcp:listen(0, [inet6, {ip, {0,0,0,0,0,0,0,1}}]) of
        {ok, L} -> _ = gen_tcp:close(L), Fun();
        {error, _} -> {skip, no_ipv6_loopback}
    end.

receive_info() ->
    receive {info, R} -> R after 5000 -> error(timeout) end.

get_request() ->
    <<"GET / HTTP/1.1\r\nhost: localhost\r\n\r\n">>.

start_tls_server(Config, Handler) ->
    #{cert := Cert, key := Key} = ?config(certs, Config),
    {ok, Ref} = h1:start_server(0, #{transport => ssl,
                                     cert => Cert, key => Key,
                                     handler => Handler,
                                     acceptors => 1}),
    Ref.

%% Connect to the IP literal: ssl sends SNI only when told to.
tls_connect(Ref, Extra) ->
    {ok, Sock} = ssl:connect({127, 0, 0, 1}, h1:server_port(Ref),
                             Extra ++ [binary, {active, false},
                                       {verify, verify_none}], 5000),
    Sock.

make_cert(Dir) ->
    Key = filename:join(Dir, "key.pem"),
    Cert = filename:join(Dir, "cert.pem"),
    _ = os:cmd(lists:flatten(io_lib:format(
        "openssl req -x509 -newkey rsa:2048 -keyout ~s -out ~s -days 1 "
        "-nodes -subj '/CN=localhost' 2>/dev/null", [Key, Cert]))),
    #{cert => Cert, key => Key}.
