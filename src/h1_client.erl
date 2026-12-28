%% Copyright (c) 2026 Benoit Chesneau.
%% SPDX-License-Identifier: Apache-2.0
%%
%% @doc HTTP/1.1 client connect helpers.
%%
%% Opens a TCP or TLS socket, starts an h1_connection in client mode,
%% transfers socket ownership, activates the connection, and waits for
%% the `connected' event (matching h2's connect/activate/wait_connected
%% sequence). The connection is not linked to the caller: it monitors
%% it, and reports every close with `{h1, Conn, {closed, Reason}}'.
-module(h1_client).

-export([connect/3]).

-type host() :: string() | binary() | inet:ip_address().

-spec connect(host(), inet:port_number(), map()) ->
    {ok, pid()} | {error, term()}.
connect(Host, Port, Opts) when is_binary(Host) ->
    connect(binary_to_list(Host), Port, Opts);
connect(Host, Port, Opts) ->
    Transport = maps:get(transport, Opts, tcp),
    Timeout = maps:get(connect_timeout, Opts, 30000),
    case Transport of
        tcp -> connect_tcp(Host, Port, Opts, Timeout);
        ssl -> connect_ssl(Host, Port, Opts, Timeout)
    end.

%% An IP literal given as a string is connected to as an address tuple.
%% Given as a string, `ssl' sends it as the TLS server name, which RFC 6066
%% §3 forbids, and an IPv6 literal such as "::1" fails to resolve. As a
%% tuple, no server name is sent; the certificate is still checked against
%% the IP address.
connect_host(Host) when is_list(Host) ->
    case inet:parse_address(Host) of
        {ok, Addr} -> Addr;
        {error, _} -> Host
    end;
connect_host(Host) ->
    Host.

connect_tcp(Host, Port, Opts, Timeout) ->
    TcpOpts = [{active, false}, {mode, binary}, {packet, raw}],
    case gen_tcp:connect(connect_host(Host), Port, TcpOpts, Timeout) of
        {ok, Socket} ->
            start_connection(host_header(Host, Port, gen_tcp), Socket, gen_tcp,
                             Opts, Timeout);
        {error, Reason} -> {error, Reason}
    end.

connect_ssl(Host, Port, Opts, Timeout) ->
    Defaults = [{active, false}, {mode, binary},
                {alpn_advertised_protocols, [<<"http/1.1">>]},
                %% RFC 9110 §4.2.2: TLS clients MUST verify the
                %% server's identity. Previously we relied on the OTP
                %% default, which was `verify_none' on older releases.
                {verify, verify_peer},
                {cacerts, cacerts()},
                {customize_hostname_check,
                    [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}]
               ++ sni_opt(Host),
    SSLOpts = merge(Defaults, maps:get(ssl_opts, Opts, [])),
    case ssl:connect(connect_host(Host), Port, SSLOpts, Timeout) of
        {ok, Socket} ->
            start_connection(host_header(Host, Port, ssl), Socket, ssl,
                             Opts, Timeout);
        {error, Reason} -> {error, Reason}
    end.

cacerts() ->
    try public_key:cacerts_get()
    catch _:_ -> []
    end.

%% A host name is sent as the TLS server name; an IP literal never is.
sni_opt(Host) ->
    case connect_host(Host) of
        Name when is_list(Name) -> [{server_name_indication, Name}];
        _ -> []
    end.

start_connection(HostHeader, Socket, Transport, Opts, Timeout) ->
    ConnOpts0 = maps:without([transport, ssl_opts, connect_timeout, timeout], Opts),
    ConnOpts = ConnOpts0#{peer_host => HostHeader},
    %% Not linked: the connection monitors us and reports every close with
    %% `{closed, Reason}', so a server closing it does not kill the caller.
    %% Without the link, each failure below must stop the connection.
    case h1_connection:start(client, Socket, self(), ConnOpts) of
        {ok, Pid} ->
            case transfer(Transport, Socket, Pid) of
                ok ->
                    case activate(Pid, Timeout) of
                        ok -> {ok, Pid};
                        {error, Reason} ->
                            try h1_connection:close(Pid) catch _:_ -> ok end,
                            {error, Reason}
                    end;
                {error, TReason} ->
                    try h1_connection:close(Pid) catch _:_ -> ok end,
                    close(Transport, Socket),
                    {error, {controlling_process_failed, TReason}}
            end;
        {error, Reason} ->
            close(Transport, Socket),
            {error, Reason}
    end.

%% activate/1 and wait_connected/2 are calls, which exit when the connection
%% is gone or the wait times out. Return the error so the caller stops the
%% connection instead of leaving it running.
activate(Pid, Timeout) ->
    try
        _ = h1_connection:activate(Pid),
        h1_connection:wait_connected(Pid, Timeout)
    catch
        exit:{Reason, {gen_statem, call, _}} -> {error, Reason}
    end.

transfer(gen_tcp, Socket, Pid) -> gen_tcp:controlling_process(Socket, Pid);
transfer(ssl, Socket, Pid) -> ssl:controlling_process(Socket, Pid).

%% The default `Host:' header: the authority of the target URI (RFC 9110
%% §7.2), so the port is left out only when it is the scheme's default, 80
%% for http and 443 for https. An IPv6 address goes in brackets (RFC 3986
%% §3.2.2).
host_header(Host, Port, Transport) ->
    case {host_name(Host), default_port(Transport)} of
        {undefined, _} -> undefined;
        {Name, Port} -> Name;
        {Name, _} -> <<Name/binary, ":", (integer_to_binary(Port))/binary>>
    end.

default_port(gen_tcp) -> 80;
default_port(ssl) -> 443.

host_name(Host) ->
    case connect_host(Host) of
        Name when is_list(Name) -> iolist_to_binary(Name);
        {_, _, _, _} = V4 -> iolist_to_binary(inet:ntoa(V4));
        {_, _, _, _, _, _, _, _} = V6 -> iolist_to_binary(["[", inet:ntoa(V6), "]"]);
        _ -> undefined
    end.

close(gen_tcp, Sock) -> _ = gen_tcp:close(Sock), ok;
close(ssl, Sock) -> _ = ssl:close(Sock), ok.

merge(Default, Override) ->
    lists:ukeymerge(1,
                    lists:ukeysort(1, Override),
                    lists:ukeysort(1, Default)).

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

host_header_test_() ->
    [?_assertEqual(<<"example.com">>, host_header("example.com", 80, gen_tcp)),
     ?_assertEqual(<<"example.com">>, host_header("example.com", 443, ssl)),
     ?_assertEqual(<<"example.com:8080">>, host_header("example.com", 8080, gen_tcp)),
     ?_assertEqual(<<"example.com:80">>, host_header("example.com", 80, ssl)),
     ?_assertEqual(<<"example.com:443">>, host_header("example.com", 443, gen_tcp)),
     ?_assertEqual(<<"127.0.0.1:8080">>, host_header("127.0.0.1", 8080, gen_tcp)),
     ?_assertEqual(<<"127.0.0.1">>, host_header({127, 0, 0, 1}, 80, gen_tcp)),
     ?_assertEqual(<<"[::1]:8443">>, host_header("::1", 8443, ssl)),
     ?_assertEqual(<<"[::1]">>, host_header({0, 0, 0, 0, 0, 0, 0, 1}, 443, ssl))].
-endif.
