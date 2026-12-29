%% Copyright (c) 2026 Benoit Chesneau.
%% SPDX-License-Identifier: Apache-2.0
%%
%%% -*- erlang -*-
%%%
%%% Streaming pure-Erlang HTTP/1.1 parser.
%%%
%%% Derived from hackney_http.erl (Apache 2.0, © 2011-2012 Loïc Hoguin,
%%% © 2013-2015 Benoit Chesneau) and livery_h1_parse_erl.erl (© enki-multimedia).
%%% Licensed under Apache 2.0 to match both upstreams.
%%%
%%% Dual-mode: auto-detects request vs response, or caller can force either.
%%%
%%% Usage
%%% -----
%%%
%%%   P0 = h1_parse_erl:parser([request]),
%%%   case h1_parse_erl:execute(P0, Bin) of
%%%       {request, Method, URI, Version, P1} -> ...;
%%%       {response, Version, Status, Reason, P1} -> ...;
%%%       {header, {Name, Value}, P1} -> ...;
%%%       {headers_complete, P1} -> ...;
%%%       {ok, Chunk, P1} -> ...;            %% body chunk (content-length or chunked)
%%%       {trailer, {Name, Value}, P1} -> ...;
%%%       {more, P1} -> ...;                 %% line/header phase needs more bytes
%%%       {more, P1, Buffer} -> ...;         %% body phase needs more bytes
%%%       {done, Rest} -> ...;               %% message complete; Rest may seed next one
%%%       {error, Reason} -> ...
%%%   end.
%%%
%%% After a header event, call execute/1 to continue without feeding new
%%% bytes. After {more, _} or {more, _, _} feed the next chunk via
%%% execute/2. After {done, Rest} create a fresh parser for the next
%%% message in the pipeline, seeded with Rest.
-module(h1_parse_erl).

-export([parser/0, parser/1]).
-export([execute/1, execute/2, finish/1]).
-export([get/2]).

%% Stateless convenience wrappers (livery-style).
-export([parse_request/1, parse_request/2]).
-export([parse_response/1, parse_response/2]).
-export([parse_chunk/1, parse_chunk/2]).
-export([parse_trailers/1]).

%% Small bstr helpers exposed for h1_message and tests.
-export([to_lower/1, trim/1, to_int/1]).

-include("h1.hrl").

-type parser() :: #h1_parser{}.
-type http_version() :: {non_neg_integer(), non_neg_integer()}.
-type status() :: 100..599.
-type http_reason() :: binary().
-type http_method() :: binary().
-type uri() :: binary().

-type parser_option() :: request | response | auto
                       | {max_line_length, pos_integer()}
                       | {max_request_line_size, pos_integer() | infinity}
                       | {max_empty_lines, non_neg_integer()}
                       | {max_header_name_size, pos_integer()}
                       | {max_header_value_size, pos_integer()}
                       | {max_headers, pos_integer()}
                       | {max_header_block_size, pos_integer()}
                       | {max_body_size, pos_integer() | infinity}
                       | {method, binary()}
                       | {status, 100..599}.

-type body_result() :: {ok, binary(), parser()}
                     | {trailer, {binary(), binary()}, parser()}
                     | {more, parser()}
                     | {more, parser(), binary()}
                     | {done, binary()}
                     | {error, term()}.

-type header_result() :: {headers_complete, parser()}
                       | {header, {binary(), binary()}, parser()}.

-type parser_result() ::
        {response, http_version(), status(), http_reason(), parser()}
      | {request, http_method(), uri(), http_version(), parser()}
      | {more, parser()}
      | header_result()
      | body_result()
      | {error, term()}.

-export_type([parser/0, parser_result/0, parser_option/0,
              http_version/0, status/0, http_method/0, uri/0]).

%% ----------------------------------------------------------------------------
%% Construction
%% ----------------------------------------------------------------------------

-spec parser() -> parser().
parser() ->
    parser([]).

-spec parser([parser_option()]) -> parser().
parser(Options) ->
    apply_options(Options, #h1_parser{}).

apply_options([], St) -> St;
apply_options([auto | R], St) -> apply_options(R, St#h1_parser{type = auto});
apply_options([request | R], St) -> apply_options(R, St#h1_parser{type = request});
apply_options([response | R], St) -> apply_options(R, St#h1_parser{type = response});
apply_options([{max_line_length, N} | R], St) when is_integer(N), N > 0 ->
    apply_options(R, St#h1_parser{max_line_length = N});
apply_options([{max_request_line_size, N} | R], St) when is_integer(N), N > 0 ->
    apply_options(R, St#h1_parser{max_request_line_size = N});
apply_options([{max_request_line_size, infinity} | R], St) ->
    apply_options(R, St#h1_parser{max_request_line_size = infinity});
apply_options([{max_empty_lines, N} | R], St) when is_integer(N), N >= 0 ->
    apply_options(R, St#h1_parser{max_empty_lines = N});
apply_options([{max_header_name_size, N} | R], St) when is_integer(N), N > 0 ->
    apply_options(R, St#h1_parser{max_header_name_size = N});
apply_options([{max_header_value_size, N} | R], St) when is_integer(N), N > 0 ->
    apply_options(R, St#h1_parser{max_header_value_size = N});
apply_options([{max_headers, N} | R], St) when is_integer(N), N > 0 ->
    apply_options(R, St#h1_parser{max_headers = N});
apply_options([{max_header_block_size, N} | R], St) when is_integer(N), N > 0 ->
    apply_options(R, St#h1_parser{max_header_block_size = N});
apply_options([{method, M} | R], St) when is_binary(M) ->
    apply_options(R, St#h1_parser{method = M});
apply_options([{status, S} | R], St)
    when is_integer(S), S >= 100, S =< 599 ->
    apply_options(R, St#h1_parser{status = S});
apply_options([{max_body_size, N} | R], St) when is_integer(N), N > 0 ->
    apply_options(R, St#h1_parser{max_body_size = N});
apply_options([{max_body_size, infinity} | R], St) ->
    apply_options(R, St#h1_parser{max_body_size = infinity});
apply_options([_ | R], St) ->
    apply_options(R, St).

%% ----------------------------------------------------------------------------
%% Introspection
%% ----------------------------------------------------------------------------

-spec get(parser(), atom() | [atom()]) -> any().
get(P, Props) when is_list(Props) -> [get_prop(X, P) || X <- Props];
get(P, Prop) -> get_prop(Prop, P).

get_prop(buffer, #h1_parser{buffer = B}) -> B;
get_prop(state, #h1_parser{state = S}) -> S;
get_prop(version, #h1_parser{version = V}) -> V;
get_prop(method, #h1_parser{method = M}) -> M;
get_prop(transfer_encoding, #h1_parser{te = TE}) -> TE;
get_prop(content_length, #h1_parser{clen = C}) -> C;
get_prop(connection, #h1_parser{connection = C}) -> C;
get_prop(content_type, #h1_parser{ctype = C}) -> C;
get_prop(upgrade, #h1_parser{upgrade = U}) -> U;
get_prop(status, #h1_parser{status = S}) -> S;
get_prop(body_framing, #h1_parser{body_framing = F}) -> F;
get_prop(expect, #h1_parser{expect = E}) -> E;
get_prop(headers, #h1_parser{partial_headers = H}) -> lists:reverse(H).

%% ----------------------------------------------------------------------------
%% Streaming API
%% ----------------------------------------------------------------------------

-spec execute(parser()) -> parser_result().
execute(St) -> execute(St, <<>>).

-spec execute(parser(), binary()) -> parser_result().
execute(#h1_parser{state = State, buffer = Buf} = St, Bin) ->
    NBuf = <<Buf/binary, Bin/binary>>,
    St1 = St#h1_parser{buffer = NBuf},
    case State of
        done           -> {done, NBuf};
        on_first_line  -> parse_first_line(NBuf, St1, 0);
        on_header      -> parse_header_step(St1);
        on_body        -> parse_body(St1);
        on_trailers    -> parse_trailer_step(St1);
        on_junk        -> skip_junk(St1)
    end.

%% ----------------------------------------------------------------------------
%% First line
%% ----------------------------------------------------------------------------

%% Skip leading empty lines before the start line (RFC 9112 §2.2
%% tolerance). Both bare-LF and CRLF empty lines are counted against
%% max_empty_lines, using the parser's persistent counter so the limit
%% holds across execute/2 feeds (a per-call counter could be reset by
%% dripping one empty line per packet).
parse_first_line(<<$\n, Rest/binary>>, St, _Empty) ->
    bump_empty_line(Rest, St);
parse_first_line(Buf, #h1_parser{max_line_length = Max,
                                 max_request_line_size = MaxReq,
                                 type = Type} = St, _Empty) ->
    %% `infinity' compares greater than any integer in Erlang term order,
    %% so an unset cap simply never trips these guards.
    case match_eol(Buf, 0) of
        nomatch when Type =:= request, byte_size(Buf) > MaxReq ->
            {error, request_line_too_long};
        nomatch when byte_size(Buf) > Max ->
            {error, line_too_long};
        nomatch ->
            {more, St};
        1 ->
            %% bare \r\n — empty line, advance and keep waiting.
            <<_:16, Rest/binary>> = Buf,
            bump_empty_line(Rest, St);
        _ ->
            dispatch_first_line(St)
    end.

bump_empty_line(_Rest, #h1_parser{empty_lines = E, max_empty_lines = Max})
    when E >= Max ->
    {error, bad_request};
bump_empty_line(Rest, #h1_parser{empty_lines = E} = St) ->
    parse_first_line(Rest, St#h1_parser{buffer = Rest, empty_lines = E + 1}, 0).

dispatch_first_line(#h1_parser{type = request} = St) ->
    parse_request_line(St);
dispatch_first_line(#h1_parser{type = response} = St) ->
    parse_response_line(St);
dispatch_first_line(#h1_parser{type = auto} = St) ->
    case parse_request_line(St) of
        {request, _M, _U, _V, _P} = R -> R;
        {error, _} -> parse_response_line(St)
    end.

match_eol(<<$\n, _/binary>>, N) -> N;
match_eol(<<_, Rest/binary>>, N) -> match_eol(Rest, N + 1);
match_eol(<<>>, _) -> nomatch.

%% --- request line -----------------------------------------------------------

parse_request_line(#h1_parser{buffer = B} = St) ->
    parse_method(B, B, 0, St).

parse_method(<<>>, _Orig, _Len, _St) -> {error, bad_request};
parse_method(<<$\r, _/binary>>, _Orig, _Len, _St) -> {error, bad_request};
parse_method(<<$\s, Rest/binary>>, Orig, Len, St) when Len > 0 ->
    parse_uri(Rest, St, binary:part(Orig, 0, Len));
parse_method(<<C, _/binary>>, _Orig, Len, _St)
  when C > 32, C < 127, C =/= $:, Len >= ?H1_MAX_METHOD_SIZE ->
    {error, method_too_long};
parse_method(<<C, Rest/binary>>, Orig, Len, St)
  when C > 32, C < 127, C =/= $: ->
    parse_method(Rest, Orig, Len + 1, St);
parse_method(_, _Orig, _Len, _St) ->
    {error, invalid_method}.

parse_uri(<<$\r, _/binary>>, _St, _M) -> {error, bad_request};
parse_uri(<<"* ", Rest/binary>>, St, Method) ->
    parse_version(Rest, St, Method, <<"*">>);
parse_uri(Bin, St, Method) ->
    parse_uri_path(Bin, Bin, 0, St, Method).

parse_uri_path(<<>>, _Orig, _Len, _St, _M) -> {error, bad_request};
parse_uri_path(<<$\r, _/binary>>, _Orig, _Len, _St, _M) -> {error, bad_request};
parse_uri_path(<<$\s, Rest/binary>>, Orig, Len, St, Method) when Len > 0 ->
    parse_version(Rest, St, Method, binary:part(Orig, 0, Len));
parse_uri_path(<<_, _/binary>>, _Orig, Len, _St, _M) when Len >= ?H1_MAX_URI_SIZE ->
    {error, uri_too_long};
parse_uri_path(<<_, Rest/binary>>, Orig, Len, St, Method) ->
    parse_uri_path(Rest, Orig, Len + 1, St, Method).

parse_version(<<"HTTP/", Hi, ".", Lo, Rest0/binary>>, St, Method, URI)
    when Hi >= $0, Hi =< $9, Lo >= $0, Lo =< $9 ->
    Version = {Hi - $0, Lo - $0},
    %% Total request-line check, once the whole line is known. The method
    %% and target scans above cap their own pieces first, so an over-long
    %% target still reports `uri_too_long' rather than this.
    case request_line_size(Method, URI) > St#h1_parser.max_request_line_size of
        true -> {error, request_line_too_long};
        false -> parse_version_done(Version, Rest0, St, Method, URI)
    end;
parse_version(_, _, _, _) ->
    {error, bad_request}.

%% method + SP + target + SP + "HTTP/x.y"
request_line_size(Method, URI) ->
    byte_size(Method) + byte_size(URI) + 10.

parse_version_done(Version, Rest0, St, Method, URI) ->
    case strip_crlf(Rest0) of
        {ok, Rest} ->
            NSt = St#h1_parser{type = request,
                               version = Version,
                               method = Method,
                               state = on_header,
                               buffer = Rest,
                               partial_headers = []},
            {request, Method, URI, Version, NSt};
        error ->
            {error, bad_request}
    end.

strip_crlf(<<"\r\n", Rest/binary>>) -> {ok, Rest};
strip_crlf(<<"\n", Rest/binary>>)   -> {ok, Rest};
strip_crlf(_)                       -> error.

%% --- response line ----------------------------------------------------------

parse_response_line(#h1_parser{buffer = B} = St) ->
    parse_response_line_sep([<<"\r\n">>, <<"\n">>], B, St).

%% No EOL found yet: the status line is incomplete, ask for more bytes
%% rather than declaring the message malformed.
parse_response_line_sep([], _B, St) ->
    {more, St};
parse_response_line_sep([Sep | Rest], B, St) ->
    case binary:split(B, Sep) of
        [Line, Tail] ->
            parse_response_version(Line, St#h1_parser{buffer = Tail});
        [B] ->
            parse_response_line_sep(Rest, B, St)
    end.

parse_response_version(<<"HTTP/", Hi, ".", Lo, $\s, Rest/binary>>, St)
    when Hi >= $0, Hi =< $9, Lo >= $0, Lo =< $9 ->
    parse_status_code(Rest, St, {Hi - $0, Lo - $0}, <<>>);
parse_response_version(_, _) ->
    {error, bad_request}.

parse_status_code(<<>>, St, Version, Acc) ->
    parse_reason_phrase(<<>>, St, Version, Acc);
parse_status_code(<<$\s, Rest/binary>>, St, Version, Acc) ->
    parse_reason_phrase(Rest, St, Version, Acc);
parse_status_code(<<$\r, _/binary>>, _St, _V, _A) ->
    {error, bad_request};
parse_status_code(<<C, Rest/binary>>, St, Version, Acc) ->
    parse_status_code(Rest, St, Version, <<Acc/binary, C>>).

parse_reason_phrase(Reason, St, Version, CodeBin) ->
    case to_int(CodeBin) of
        {ok, Status} when Status >= 100, Status =< 599 ->
            NSt = St#h1_parser{type = response,
                               version = Version,
                               status = Status,
                               state = on_header,
                               partial_headers = []},
            {response, Version, Status, Reason, NSt};
        _ ->
            {error, bad_request}
    end.

%% ----------------------------------------------------------------------------
%% Headers
%% ----------------------------------------------------------------------------

parse_header_step(#h1_parser{header_count = N, max_headers = Max})
    when N >= Max ->
    {error, too_many_headers};
parse_header_step(#h1_parser{} = St) ->
    parse_header_line(St).

%% Bound the whole header (or trailer) block so a peer can't grow the
%% buffer without end, whether by dribbling a line that never terminates
%% or by stacking headers that stay under the per-field and count limits.
%% Locate the line terminator within the remaining header-block budget
%% first so coalesced body (or pipelined) bytes after the headers do not
%% count against max_header_block_size.
%%
%% Invariant: `header_bytes' counts only original wire bytes already
%% removed from `buffer'. When `folded_line' holds a completed line
%% awaiting obs-fold lookahead, its wire bytes are already counted in
%% `header_bytes' and are never placed back into `buffer'.
parse_header_line(#h1_parser{folded_line = Line, buffer = <<>>,
                             header_bytes = HB,
                             max_header_block_size = Max} = St)
    when Line =/= undefined ->
    case HB >= Max of
        true  -> {error, header_block_too_large};
        false -> {more, St}
    end;
parse_header_line(#h1_parser{folded_line = Line,
                             buffer = <<$\s, _/binary>> = B} = St)
    when Line =/= undefined ->
    obs_fold(Line, B, St#h1_parser{folded_line = undefined});
parse_header_line(#h1_parser{folded_line = Line,
                             buffer = <<$\t, _/binary>> = B} = St)
    when Line =/= undefined ->
    obs_fold(Line, B, St#h1_parser{folded_line = undefined});
parse_header_line(#h1_parser{folded_line = Line, buffer = B} = St)
    when Line =/= undefined ->
    emit_header_line(Line, B, St#h1_parser{folded_line = undefined});
parse_header_line(#h1_parser{header_bytes = HB,
                             max_header_block_size = Max})
    when HB >= Max ->
    {error, header_block_too_large};
parse_header_line(#h1_parser{buffer = <<>>} = St) ->
    {more, St};
parse_header_line(#h1_parser{buffer = B, header_bytes = HB,
                             max_header_block_size = Max} = St) ->
    Remaining = Max - HB,
    BufLen = byte_size(B),
    Match = case BufLen =< Remaining of
        true  -> binary:match(B, <<"\n">>);
        false -> binary:match(B, <<"\n">>, [{scope, {0, Remaining}}])
    end,
    case Match of
        nomatch ->
            case BufLen >= Remaining of
                true  -> {error, header_block_too_large};
                false -> {more, St}
            end;
        {Pos, 1} ->
            LineBytes = Pos + 1,
            RestLen = BufLen - LineBytes,
            St1 = St#h1_parser{header_bytes = HB + LineBytes},
            dispatch_header_line(line_before_lf(B, Pos),
                                 binary:part(B, LineBytes, RestLen), St1)
    end.

%% Bytes before the LF, dropping a trailing CR when the line ended in CRLF.
line_before_lf(B, Pos) ->
    case Pos > 0 andalso binary:at(B, Pos - 1) =:= $\r of
        true  -> binary:part(B, 0, Pos - 1);
        false -> binary:part(B, 0, Pos)
    end.

%% End of headers — enforce RFC 9112 §6.1 (CL + TE).
dispatch_header_line(<<>>, Rest, St) ->
    case finalize_headers(St#h1_parser{buffer = Rest,
                                       state = on_body,
                                       folded_line = undefined}) of
        {ok, St1} -> {headers_complete, St1};
        {error, _} = E -> E
    end;
dispatch_header_line(_Line, _Rest,
                     #h1_parser{header_bytes = HB,
                                max_header_block_size = Max})
    when HB >= Max ->
    %% A non-empty line already exhausted the header-block budget, leaving
    %% no room for the terminating empty line.
    {error, header_block_too_large};
dispatch_header_line(Line, <<>>, St) ->
    %% Hold the completed line until at least one following byte arrives so
    %% a continuation line starting with SP/HTAB folds identically across
    %% any socket segment boundary (RFC 9112 §5.2).
    {more, St#h1_parser{folded_line = Line, buffer = <<>>}};
dispatch_header_line(Line, <<$\s, _/binary>> = Rest, St) ->
    obs_fold(Line, Rest, St);
dispatch_header_line(Line, <<$\t, _/binary>> = Rest, St) ->
    obs_fold(Line, Rest, St);
dispatch_header_line(Line, Rest, St) ->
    emit_header_line(Line, Rest, St).

emit_header_line(Line, Rest, St) ->
    case split_header(Line) of
        {ok, Key0, Value} ->
            MaxName = St#h1_parser.max_header_name_size,
            MaxVal = St#h1_parser.max_header_value_size,
            if
                byte_size(Key0) > MaxName ->
                    {error, header_name_too_long};
                byte_size(Value) > MaxVal ->
                    {error, header_value_too_long};
                true ->
                    %% Normalize to lowercase so callers can do simple
                    %% proplists lookups and the event shape matches h2
                    %% (which requires lowercase header names on the wire).
                    Key = to_lower(Key0),
                    St1 = absorb_header(Key, Value,
                                        St#h1_parser{buffer = Rest,
                                                     header_count =
                                                         St#h1_parser.header_count + 1}),
                    {header, {Key, Value}, St1}
            end;
        {error, R} ->
            {error, R}
    end.

%% RFC 9112 §5.2: accept obs-fold by rewriting the leading whitespace to a
%% single space, re-checking the folded value against max_header_value_size
%% and bounding the continuation line against max_header_block_size without
%% scanning or copying any body bytes coalesced after the headers.
%% When the continuation line is incomplete, keep `Line' in `folded_line'
%% and leave only the unconsumed continuation bytes in `buffer' so every
%% original wire byte is counted in `header_bytes' exactly once.
obs_fold(Line, Rest, #h1_parser{header_bytes = HB,
                                max_header_block_size = MaxBlock,
                                max_header_value_size = MaxVal,
                                max_header_name_size = MaxName} = St) ->
    Remaining = MaxBlock - HB,
    MaxLine = MaxVal + MaxName + 2,
    Tail = binary:part(Rest, 1, byte_size(Rest) - 1),
    TailLen = byte_size(Tail),
    ScopeLen = min(TailLen, max(0, Remaining - 1)),
    case binary:match(Tail, <<"\n">>, [{scope, {0, ScopeLen}}]) of
        {ContPos, 1} ->
            ContBytes = ContPos + 2,
            ContLine = line_before_lf(Tail, ContPos),
            FoldedLen = byte_size(Line) + 1 + byte_size(ContLine),
            if
                FoldedLen > MaxLine ->
                    {error, header_value_too_long};
                HB + ContBytes > MaxBlock ->
                    {error, header_block_too_large};
                true ->
                    NewLine = <<Line/binary, $\s, ContLine/binary>>,
                    NewRest = binary:part(Tail, ContPos + 1,
                                          TailLen - (ContPos + 1)),
                    dispatch_header_line(
                        NewLine, NewRest,
                        St#h1_parser{header_bytes = HB + ContBytes})
            end;
        nomatch ->
            TrailingCR = case TailLen > 0 andalso
                              binary:at(Tail, TailLen - 1) =:= $\r of
                true  -> 1;
                false -> 0
            end,
            if
                HB + byte_size(Rest) >= MaxBlock ->
                    {error, header_block_too_large};
                byte_size(Line) + 1 + TailLen - TrailingCR > MaxLine ->
                    {error, header_value_too_long};
                true ->
                    {more, St#h1_parser{folded_line = Line, buffer = Rest}}
            end
    end.

split_header(Line) ->
    case binary:split(Line, <<":">>) of
        [_] -> {error, invalid_header_name};
        [Key, Value] ->
            case valid_header_name(Key) of
                true -> {ok, Key, trim(Value)};
                false -> {error, invalid_header_name}
            end
    end.

valid_header_name(<<>>) -> false;
valid_header_name(Bin) -> valid_header_name_1(Bin).

valid_header_name_1(<<>>) -> true;
valid_header_name_1(<<C, Rest/binary>>)
    when C > 32, C =/= 127, C =/= $:, C =/= $(, C =/= $), C =/= $,, C =/= $/,
         C =/= $;, C =/= $<, C =/= $=, C =/= $>, C =/= $?, C =/= $@,
         C =/= $[, C =/= $\\, C =/= $], C =/= ${, C =/= $}, C =/= $" ->
    valid_header_name_1(Rest);
valid_header_name_1(_) ->
    false.

%% Capture fast-path headers into the parser record (lowercased).
absorb_header(Key, Value, St) ->
    St1 = St#h1_parser{partial_headers = [{Key, Value} | St#h1_parser.partial_headers]},
    update_fast_path(Key, Value, St1).

%% Byte-size dispatch avoids to_lower/1 on every header (hackney trick).
%% Key is already lowercased before we get here, so the per-bucket
%% clauses just pattern-match the expected binary directly.
update_fast_path(Key, Value, St) ->
    case byte_size(Key) of
        14 -> maybe_set_clen(Key, Value, St);
        17 -> maybe_set_te(Key, Value, St);
        10 -> maybe_set_connection(Key, Value, St);
        12 -> maybe_set_ctype(Key, Value, St);
        7  -> maybe_set_upgrade(Key, Value, St);
        6  -> maybe_set_expect(Key, Value, St);
        _  -> St
    end.

%% RFC 9110 §8.6 / RFC 9112 §6.3: a single Content-Length header with a
%% list of mismatched values (`5, 7'), or multiple Content-Length
%% headers carrying different values, MUST be rejected. Duplicates with
%% matching values are allowed and collapse to a single value.
maybe_set_clen(<<"content-length">>, V, St) ->
    case parse_clen_value(V) of
        {ok, N}      -> fold_clen(N, St);
        bad_int      -> St#h1_parser{clen = bad_int};
        conflict     -> St#h1_parser{clen = conflict}
    end;
maybe_set_clen(_, _, St) -> St.

parse_clen_value(V) ->
    Parts = [trim(P) || P <- binary:split(V, <<",">>, [global])],
    parse_clen_parts(Parts, undefined).

parse_clen_parts([], Acc) -> {ok, Acc};
parse_clen_parts([P | Rest], Acc) ->
    case to_int(P) of
        {ok, N} when N >= 0 ->
            case Acc of
                undefined -> parse_clen_parts(Rest, N);
                N         -> parse_clen_parts(Rest, N);
                _Other    -> conflict
            end;
        _ ->
            bad_int
    end.

fold_clen(N, #h1_parser{clen = undefined} = St) -> St#h1_parser{clen = N};
fold_clen(N, #h1_parser{clen = N} = St)         -> St;
fold_clen(_, #h1_parser{clen = bad_int}  = St)  -> St;
fold_clen(_, #h1_parser{} = St)                 -> St#h1_parser{clen = conflict}.

maybe_set_te(<<"transfer-encoding">>, V, St) ->
    St#h1_parser{te = to_lower(V)};
maybe_set_te(_, _, St) -> St.

maybe_set_connection(<<"connection">>, V, #h1_parser{connection = undefined} = St) ->
    St#h1_parser{connection = to_lower(V)};
maybe_set_connection(<<"connection">>, V, #h1_parser{connection = Prev} = St) ->
    Lower = to_lower(V),
    St#h1_parser{connection = <<Prev/binary, $,, Lower/binary>>};
maybe_set_connection(_, _, St) -> St.

maybe_set_ctype(<<"content-type">>, V, St) ->
    St#h1_parser{ctype = to_lower(V)};
maybe_set_ctype(_, _, St) -> St.

maybe_set_upgrade(<<"upgrade">>, V, St) ->
    St#h1_parser{upgrade = to_lower(V)};
maybe_set_upgrade(_, _, St) -> St.

maybe_set_expect(<<"expect">>, V, St) ->
    St#h1_parser{expect = to_lower(V)};
maybe_set_expect(_, _, St) -> St.

%% RFC 9112 §6.1: a Content-Length that differs between occurrences is
%% a smuggling vector — reject.
finalize_headers(#h1_parser{clen = conflict}) ->
    {error, conflicting_content_length};
%% RFC 9112 §6.1: Content-Length + Transfer-Encoding on the same message
%% must be rejected. Prevents request smuggling.
finalize_headers(#h1_parser{te = TE, clen = CL} = St)
    when TE =/= undefined, CL =/= undefined, CL =/= bad_int ->
    case has_chunked(TE) of
        true  -> {error, conflicting_framing};
        false -> finalize_framing(St)
    end;
finalize_headers(#h1_parser{clen = bad_int}) ->
    {error, bad_request};
%% RFC 9112 §6.1: HTTP/1.0 senders MUST NOT use Transfer-Encoding.
finalize_headers(#h1_parser{version = {1, 0}, te = TE})
    when TE =/= undefined ->
    {error, te_on_http_1_0};
finalize_headers(St) ->
    finalize_framing(St).

has_chunked(TE) ->
    %% Transfer-Encoding may be a list: "gzip, chunked".
    lists:any(fun(X) -> trim(X) =:= <<"chunked">> end,
              binary:split(TE, <<",">>, [global])).

%% Compute the single framing decision used by parse_body. Called once
%% at end-of-headers so the body loop has a tight dispatch.
finalize_framing(#h1_parser{} = St) ->
    {ok, St#h1_parser{body_framing = pick_framing(St)}}.

pick_framing(#h1_parser{type = request, clen = CL, te = TE}) ->
    %% RFC 9112 §6.3: absent both framing headers, a request body is empty.
    case {TE, CL} of
        {undefined, undefined} -> no_body;
        {undefined, 0}         -> no_body;
        {undefined, N} when is_integer(N) -> {content_length, N};
        {_, _} ->
            case has_chunked(TE) of
                true  -> chunked;
                false -> {content_length, default_cl(CL)}
            end
    end;
pick_framing(#h1_parser{type = response, method = Method, status = Status,
                        clen = CL, te = TE}) ->
    %% RFC 9112 §6.3: no body for HEAD / 1xx / 204 / 304, regardless of
    %% framing headers. Protects the client from buggy servers that send
    %% Content-Length: N on a bodyless status.
    case no_body_response(Method, Status) of
        true  -> no_body;
        false ->
            case {TE, CL} of
                {TE, _} when TE =/= undefined ->
                    case has_chunked(TE) of
                        true  -> chunked;
                        false -> close_delimited
                    end;
                {_, 0}                              -> no_body;
                {_, N} when is_integer(N), N > 0    -> {content_length, N};
                {undefined, undefined}              -> close_delimited
            end
    end;
pick_framing(#h1_parser{}) ->
    %% auto-mode parser at body time shouldn't happen; treat as no body.
    no_body.

no_body_response(<<"HEAD">>, _)                         -> true;
no_body_response(_, Status) when is_integer(Status),
                                 Status >= 100,
                                 Status < 200           -> true;
no_body_response(_, 204)                                -> true;
no_body_response(_, 304)                                -> true;
no_body_response(_, _)                                  -> false.

default_cl(undefined) -> 0;
default_cl(N) when is_integer(N) -> N.

%% ----------------------------------------------------------------------------
%% Body
%% ----------------------------------------------------------------------------

parse_body(#h1_parser{body_framing = no_body, buffer = B}) ->
    {done, B};
parse_body(#h1_parser{body_framing = undefined} = St) ->
    %% Compute lazily if finalize_framing wasn't called (auto mode).
    parse_body(St#h1_parser{body_framing = pick_framing(St)});
parse_body(#h1_parser{body_state = waiting, body_framing = chunked,
                      max_body_size = Max} = St) ->
    parse_body(St#h1_parser{body_state =
        {stream, fun te_chunked/2, {waiting_size, Max}, fun ce_identity/1}});
parse_body(#h1_parser{body_state = waiting,
                      body_framing = {content_length, 0}, buffer = B}) ->
    {done, B};
parse_body(#h1_parser{body_state = waiting,
                      body_framing = {content_length, N}} = St)
    when is_integer(N), N > 0 ->
    parse_body(St#h1_parser{body_state =
        {stream, fun te_identity/2, {0, N}, fun ce_identity/1}});
parse_body(#h1_parser{body_state = waiting,
                      body_framing = close_delimited} = St) ->
    parse_body(St#h1_parser{body_state =
        {stream, fun te_close/2, undefined, fun ce_identity/1}});
parse_body(#h1_parser{body_state = done, buffer = B}) ->
    {done, B};
parse_body(#h1_parser{buffer = B, body_state = {stream, _, _, _}} = St)
    when byte_size(B) > 0 ->
    transfer_decode(B, St#h1_parser{buffer = <<>>});
parse_body(#h1_parser{} = St) ->
    {more, St, <<>>}.

%% Finalize a close-delimited body when the socket has been closed. The
%% parser cannot tell whether a close-delimited response is complete by
%% looking at bytes alone — the connection driver must call this on
%% `tcp_closed' / `ssl_closed'.
-spec finish(parser()) -> {done, binary()} | {error, term()}.
finish(#h1_parser{body_framing = close_delimited, buffer = B}) ->
    {done, B};
finish(#h1_parser{body_framing = no_body, buffer = B}) ->
    {done, B};
finish(#h1_parser{body_state = done, buffer = B}) ->
    {done, B};
finish(#h1_parser{}) ->
    {error, incomplete}.

transfer_decode(Data, #h1_parser{
    body_state = {stream, TD, TS, CD}, buffer = Buf} = St) ->
    case TD(Data, TS) of
        {ok, Data2, TS2} ->
            case enforce_body_size(Data2, St) of
                {ok, St1} ->
                    content_decode(CD, Data2,
                        St1#h1_parser{body_state = {stream, TD, TS2, CD}});
                {error, R} -> {error, R}
            end;
        {ok, Data2, Rest, TS2} ->
            case enforce_body_size(Data2, St) of
                {ok, St1} ->
                    content_decode(CD, Data2,
                        St1#h1_parser{buffer = Rest,
                                      body_state = {stream, TD, TS2, CD}});
                {error, R} -> {error, R}
            end;
        {chunk_ok, Chunk, Rest} ->
            case enforce_body_size(Chunk, St) of
                {ok, St1} -> {ok, Chunk, St1#h1_parser{buffer = Rest}};
                {error, R} -> {error, R}
            end;
        {chunk_done, Rest} ->
            parse_trailer_step(St#h1_parser{buffer = Rest,
                                            state = on_trailers,
                                            body_state = done,
                                            header_count = 0,
                                            header_bytes = 0,
                                            folded_line = undefined});
        more ->
            {more, St#h1_parser{buffer = Data}, Buf};
        {more, TS2} ->
            {more, St#h1_parser{buffer = Data,
                                body_state = {stream, TD, TS2, CD}}, Buf};
        {done, Rest} ->
            {done, Rest};
        {done, Data2, Rest} ->
            case enforce_body_size(Data2, St) of
                {ok, St1} ->
                    content_decode(CD, Data2,
                        St1#h1_parser{buffer = Rest, body_state = done});
                {error, R} -> {error, R}
            end;
        {done, Data2, _Total, Rest} ->
            case enforce_body_size(Data2, St) of
                {ok, St1} ->
                    content_decode(CD, Data2,
                        St1#h1_parser{buffer = Rest, body_state = done});
                {error, R} -> {error, R}
            end;
        done ->
            {done, <<>>};
        {error, R} ->
            {error, R}
    end.

enforce_body_size(_Data, #h1_parser{max_body_size = infinity} = St) ->
    {ok, St};
enforce_body_size(Data, #h1_parser{body_read = R, max_body_size = Max} = St) ->
    case R + byte_size(Data) of
        N when N > Max -> {error, body_too_large};
        N              -> {ok, St#h1_parser{body_read = N}}
    end.

content_decode(CD, Data, St) ->
    case CD(Data) of
        {ok, Data2} -> {ok, Data2, St};
        {error, R} -> {error, R}
    end.

ce_identity(Data) -> {ok, Data}.

%% --- identity body decoder --------------------------------------------------

te_identity(Data, {Streamed, Total})
    when (Streamed + byte_size(Data)) < Total ->
    {ok, Data, {Streamed + byte_size(Data), Total}};
te_identity(Data, {Streamed, Total}) ->
    Size = Total - Streamed,
    <<Data2:Size/binary, Rest/binary>> = Data,
    {done, Data2, Total, Rest}.

%% --- close-delimited body decoder ------------------------------------------
%% Emits every byte as a data chunk. The connection driver must call
%% `h1_parse_erl:finish/1' on socket close to produce the final `done'.
te_close(Data, _State) -> {ok, Data, undefined}.

%% --- chunked body decoder ---------------------------------------------------

te_chunked(<<>>, _) -> more;
te_chunked(Data, {waiting_size, Max}) ->
    case read_size(Data) of
        {ok, 0, Rest} -> {chunk_done, Rest};
        %% Reject a chunk whose declared size alone exceeds the whole
        %% body budget: otherwise the parser would buffer that many raw
        %% bytes before enforce_body_size/2 ever runs on the chunk.
        {ok, Size, _Rest} when Max =/= infinity, Size > Max ->
            {error, body_too_large};
        {ok, Size, Rest} ->
            case read_chunk(Rest, Size) of
                {ok, Chunk, Rest2} -> {chunk_ok, Chunk, Rest2};
                eof -> more
            end;
        eof -> more;
        {error, R} -> {error, R}
    end.

read_size(Data) -> read_size(Data, 0, 0).

read_size(<<>>, _, _) -> eof;
read_size(<<"\r\n", Rest/binary>>, Size, Len) when Len > 0 ->
    {ok, Size, Rest};
read_size(<<"\n", Rest/binary>>, Size, Len) when Len > 0 ->
    {ok, Size, Rest};
read_size(<<"\r\n", _/binary>>, _, 0) -> eof;
read_size(<<"\n", _/binary>>, _, 0) -> eof;
%% A segment boundary between the CR and LF of the size line: the CR is
%% the start of a terminator, not a bad digit. Wait for the LF.
read_size(<<"\r">>, _, _) -> eof;
read_size(<<$;, Rest/binary>>, Size, Len) when Len > 0 ->
    skip_ext(Rest, Size, 0);
read_size(<<$\s, Rest/binary>>, Size, Len) when Len > 0 ->
    skip_ext(Rest, Size, 0);
%% DoS guard: a chunk-size line with more than 16 hex digits describes a
%% body larger than any 64-bit size and is almost certainly hostile.
read_size(<<C, _/binary>>, _, Len)
    when Len >= ?H1_MAX_CHUNK_SIZE_HEX,
         ((C >= $0 andalso C =< $9)
          orelse (C >= $a andalso C =< $f)
          orelse (C >= $A andalso C =< $F)) ->
    {error, chunk_size_too_long};
read_size(<<C, Rest/binary>>, Size, Len) when C >= $0, C =< $9 ->
    read_size(Rest, (Size bsl 4) bor (C - $0), Len + 1);
read_size(<<C, Rest/binary>>, Size, Len) when C >= $a, C =< $f ->
    read_size(Rest, (Size bsl 4) bor (C - $a + 10), Len + 1);
read_size(<<C, Rest/binary>>, Size, Len) when C >= $A, C =< $F ->
    read_size(Rest, (Size bsl 4) bor (C - $A + 10), Len + 1);
read_size(_, _, _) ->
    {error, invalid_chunk_size}.

skip_ext(<<"\r\n", Rest/binary>>, Size, _Len) -> {ok, Size, Rest};
skip_ext(<<"\n", Rest/binary>>, Size, _Len) -> {ok, Size, Rest};
skip_ext(<<>>, _, _Len) -> eof;
%% DoS guard: a chunk-extension that never terminates would otherwise
%% let the buffer grow without bound while we scan for CRLF.
skip_ext(_, _, Len) when Len >= ?H1_MAX_CHUNK_EXT_SIZE ->
    {error, chunk_size_too_long};
skip_ext(<<_, Rest/binary>>, Size, Len) -> skip_ext(Rest, Size, Len + 1).

read_chunk(Data, Size) ->
    case Data of
        <<Chunk:Size/binary, "\r\n", Rest/binary>> ->
            {ok, Chunk, Rest};
        <<Chunk:Size/binary, "\n", Rest/binary>> ->
            {ok, Chunk, Rest};
        <<_:Size/binary, Rest/binary>> when byte_size(Rest) >= 2 ->
            {error, invalid_chunk_terminator};
        _ ->
            eof
    end.

%% ----------------------------------------------------------------------------
%% Trailers (after the final 0-size chunk)
%% ----------------------------------------------------------------------------

parse_trailer_step(#h1_parser{folded_line = Line} = St)
    when Line =/= undefined ->
    %% A completed trailer line is awaiting obs-fold lookahead: resolve it
    %% before checking for the terminating empty line so a trailing CRLF
    %% cannot drop the pending trailer.
    parse_trailer_line(St);
parse_trailer_step(#h1_parser{buffer = B, header_bytes = HB,
                              max_header_block_size = Max} = St) ->
    case match_crlf_prefix(B) of
        crlf when HB > 0, HB + 2 > Max ->
            {error, header_block_too_large};
        crlf ->
            <<_:16, Rest/binary>> = B,
            {done, Rest};
        lf when HB > 0, HB + 1 > Max ->
            {error, header_block_too_large};
        lf ->
            <<_:8, Rest/binary>> = B,
            {done, Rest};
        more ->
            {more, St#h1_parser{state = on_trailers}, <<>>};
        no ->
            parse_trailer_line(St)
    end.

parse_trailer_line(St) ->
    case parse_header_line(St#h1_parser{state = on_trailers}) of
        {headers_complete, St1} ->
            {done, St1#h1_parser.buffer};
        {header, {K, V}, St1} ->
            %% RFC 9110 §6.5.1: a handful of fields MUST NOT
            %% appear in trailers. K is already lowercased.
            case forbidden_trailer(K) of
                true  -> {error, forbidden_trailer};
                false -> {trailer, {K, V}, St1}
            end;
        Other ->
            Other
    end.

forbidden_trailer(<<"content-length">>)       -> true;
forbidden_trailer(<<"transfer-encoding">>)    -> true;
forbidden_trailer(<<"trailer">>)              -> true;
forbidden_trailer(<<"content-type">>)         -> true;
forbidden_trailer(<<"content-encoding">>)     -> true;
forbidden_trailer(<<"content-range">>)        -> true;
forbidden_trailer(<<"host">>)                 -> true;
forbidden_trailer(<<"expect">>)               -> true;
forbidden_trailer(<<"max-forwards">>)         -> true;
forbidden_trailer(<<"cache-control">>)        -> true;
forbidden_trailer(<<"te">>)                   -> true;
forbidden_trailer(<<"connection">>)           -> true;
forbidden_trailer(<<"authorization">>)        -> true;
forbidden_trailer(<<"proxy-authenticate">>)   -> true;
forbidden_trailer(<<"proxy-authorization">>)  -> true;
forbidden_trailer(<<"set-cookie">>)           -> true;
forbidden_trailer(<<"cookie">>)               -> true;
forbidden_trailer(_)                          -> false.

match_crlf_prefix(<<"\r\n", _/binary>>) -> crlf;
match_crlf_prefix(<<"\n", _/binary>>) -> lf;
match_crlf_prefix(<<"\r">>) -> more;
match_crlf_prefix(<<>>) -> more;
match_crlf_prefix(_) -> no.

%% ----------------------------------------------------------------------------
%% Junk skipping (on keep-alive, between messages)
%% ----------------------------------------------------------------------------

skip_junk(#h1_parser{buffer = B} = St) ->
    case binary:split(B, <<"\r\n">>) of
        [<<>>, Rest] ->
            {more, St#h1_parser{buffer = Rest, state = on_first_line}};
        [_Line, Rest] ->
            skip_junk(St#h1_parser{buffer = Rest});
        [B] ->
            {more, St}
    end.

%% ----------------------------------------------------------------------------
%% Stateless convenience wrappers
%% ----------------------------------------------------------------------------

-type request_result() ::
        {ok, http_method(), binary(), binary(), http_version(),
             [{binary(), binary()}], binary()}
      | {more, binary()}
      | {error, term()}.

%% @doc Parse a full request head in one call (for callers who already
%% have the complete bytes buffered). Returns path + query-string split.
-spec parse_request(binary()) -> request_result().
parse_request(Data) -> parse_request(Data, #{}).

-spec parse_request(binary(), map()) -> request_result().
parse_request(Data, Opts) ->
    P = parser([request | map_opts(Opts)]),
    consume_head(execute(P, Data), request, Data, []).

-type response_result() ::
        {ok, http_version(), status(), http_reason(),
             [{binary(), binary()}], binary()}
      | {more, binary()}
      | {error, term()}.

-spec parse_response(binary()) -> response_result().
parse_response(Data) -> parse_response(Data, #{}).

-spec parse_response(binary(), map()) -> response_result().
parse_response(Data, Opts) ->
    P = parser([response | map_opts(Opts)]),
    consume_head(execute(P, Data), response, Data, []).

map_opts(Opts) ->
    maps:fold(fun(K, V, A) -> [{K, V} | A] end, [], Opts).

consume_head({request, M, URI, V, P}, request, _Data, _Headers) ->
    collect_headers(execute(P), M, URI, V, []);
consume_head({response, V, S, R, P}, response, _Data, _Headers) ->
    collect_headers_resp(execute(P), V, S, R, []);
consume_head({more, _}, _, Data, _) ->
    {more, Data};
consume_head({error, _} = E, _, _, _) ->
    E.

collect_headers({header, KV, P}, M, U, V, Acc) ->
    collect_headers(execute(P), M, U, V, [KV | Acc]);
collect_headers({headers_complete, P}, M, U, V, Acc) ->
    {Path, Qs} = split_path(U),
    {ok, M, Path, Qs, V, lists:reverse(Acc), P#h1_parser.buffer};
collect_headers({more, P}, _, _, _, _) ->
    {more, P#h1_parser.buffer};
collect_headers({error, _} = E, _, _, _, _) ->
    E.

collect_headers_resp({header, KV, P}, V, S, R, Acc) ->
    collect_headers_resp(execute(P), V, S, R, [KV | Acc]);
collect_headers_resp({headers_complete, P}, V, S, R, Acc) ->
    {ok, V, S, R, lists:reverse(Acc), P#h1_parser.buffer};
collect_headers_resp({more, P}, _, _, _, _) ->
    {more, P#h1_parser.buffer};
collect_headers_resp({error, _} = E, _, _, _, _) ->
    E.

split_path(URI) ->
    case binary:split(URI, <<"?">>) of
        [URI]   -> {URI, <<>>};
        [P, Q]  -> {P, Q}
    end.

%% @doc Stateless chunk parser (livery style) — useful when caller drives
%% the body loop directly.
parse_chunk(Data) -> parse_chunk(Data, ?H1_MAX_CHUNK_SIZE).
parse_chunk(Data, MaxSize) ->
    case read_size(Data) of
        {ok, 0, Rest} -> {done, Rest};
        {ok, Size, _Rest} when Size > MaxSize -> {error, chunk_too_large};
        {ok, Size, Rest} ->
            case read_chunk(Rest, Size) of
                {ok, Chunk, Rest2} -> {ok, Chunk, Rest2};
                eof -> {more, Data};
                {error, R} -> {error, R}
            end;
        eof -> {more, Data};
        {error, R} -> {error, R}
    end.

parse_trailers(Data) ->
    parse_trailers_loop(Data, []).

parse_trailers_loop(<<"\r\n", Rest/binary>>, Acc) ->
    {ok, lists:reverse(Acc), Rest};
parse_trailers_loop(<<"\n", Rest/binary>>, Acc) ->
    {ok, lists:reverse(Acc), Rest};
parse_trailers_loop(<<>>, _Acc) ->
    {more, <<>>};
parse_trailers_loop(Data, Acc) ->
    case binary:split(Data, [<<"\r\n">>, <<"\n">>]) of
        [Data] -> {more, Data};
        [Line, Rest] ->
            case split_header(Line) of
                {ok, K, V} -> parse_trailers_loop(Rest, [{K, V} | Acc]);
                {error, R} -> {error, R}
            end
    end.

%% ----------------------------------------------------------------------------
%% Binary/string helpers (inlined to avoid hackney_bstr dependency)
%% ----------------------------------------------------------------------------

-spec to_lower(binary()) -> binary().
to_lower(Bin) when is_binary(Bin) ->
    case has_upper(Bin) of
        false -> Bin;
        true  -> << <<(to_lower_char(C))>> || <<C>> <= Bin >>
    end.

has_upper(<<>>) -> false;
has_upper(<<C, _/binary>>) when C >= $A, C =< $Z -> true;
has_upper(<<_, Rest/binary>>) -> has_upper(Rest).

to_lower_char(C) when C >= $A, C =< $Z -> C + 32;
to_lower_char(C) -> C.

-spec trim(binary()) -> binary().
trim(Bin) ->
    trim_trailing(trim_leading(Bin)).

trim_leading(<<C, Rest/binary>>) when C =:= $\s; C =:= $\t ->
    trim_leading(Rest);
trim_leading(B) -> B.

trim_trailing(<<>>) -> <<>>;
trim_trailing(B) ->
    Sz = byte_size(B) - 1,
    case binary:at(B, Sz) of
        C when C =:= $\s; C =:= $\t ->
            trim_trailing(binary:part(B, 0, Sz));
        _ ->
            B
    end.

-spec to_int(binary()) -> {ok, non_neg_integer()} | false.
to_int(Bin) ->
    try
        {ok, binary_to_integer(Bin)}
    catch
        _:_ -> false
    end.

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

to_lower_test_() ->
    Lower = <<"content-type">>,
    Boundary = <<"@`[{123-_\x80\xff">>,
    [?_assertEqual(<<"hello world">>, to_lower(<<"Hello World">>)),
     ?_assertEqual(<<"">>, to_lower(<<"">>)),
     ?_assertEqual(<<"a1b2c3">>, to_lower(<<"A1B2C3">>)),
     ?_assertEqual(<<"@az[">>, to_lower(<<"@AZ[">>)),
     ?_assertEqual(Lower, to_lower(Lower)),
     ?_assert(erts_debug:same(Lower, to_lower(Lower))),
     ?_assert(erts_debug:same(Boundary, to_lower(Boundary)))].

trim_test_() ->
    [?_assertEqual(<<"abc">>, trim(<<" \tabc \t">>)),
     ?_assertEqual(<<"">>, trim(<<"">>)),
     ?_assertEqual(<<"a b">>, trim(<<" a b ">>))].

to_int_test_() ->
    [?_assertEqual({ok, 42}, to_int(<<"42">>)),
     ?_assertEqual(false,    to_int(<<"xx">>)),
     ?_assertEqual(false,    to_int(<<"">>))].

-endif.
