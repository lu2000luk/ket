#!/usr/bin/env escript
%% A fake KRM for Ket.Krm.LocalTest (26 §20 "Self-monitor"): `krm --config <krm.toml> run [--parent-watch]`.
%% It reads the endpoint from krm.toml, says hello over the Unix socket like the agent (POST /krm/v1/hello) and
%% records what happened in files next to the copy the test runs (dirname of the script):
%%   starts             one line per start
%%   args               the argv of the last start
%%   hello              the HTTP answer of the hello
%%   parent_watch_exit  written when stdin closed under --parent-watch
%% A file `mode` holding "crash" makes it exit with status 3 right after the start line.
main(Args) ->
    Dir = filename:dirname(escript:script_name()),
    file:write_file(filename:join(Dir, "starts"), <<"start\n">>, [append]),
    file:write_file(filename:join(Dir, "args"), io_lib:format("~p.~n", [Args])),
    case mode(Dir) of
        "crash" ->
            halt(3);
        _ ->
            {ok, Toml} = file:read_file(arg("--config", Args)),
            Answer = hello(endpoint(Toml)),
            file:write_file(filename:join(Dir, "hello"), Answer),
            case lists:member("--parent-watch", Args) of
                true ->
                    wait_eof(),
                    file:write_file(filename:join(Dir, "parent_watch_exit"), <<"1">>),
                    halt(0);
                false ->
                    timer:sleep(infinity)
            end
    end.

mode(Dir) ->
    case file:read_file(filename:join(Dir, "mode")) of
        {ok, M} -> string:trim(binary_to_list(M));
        _ -> "hello"
    end.

arg(Name, [Name, V | _]) -> V;
arg(Name, [_ | T]) -> arg(Name, T).

endpoint(Toml) ->
    {match, [Path]} = re:run(Toml, "endpoint = \"unix://([^\"]+)\"", [{capture, all_but_first, list}]),
    Path.

hello(Sock) ->
    {ok, S} = gen_tcp:connect({local, Sock}, 0, [binary, {active, false}]),
    Body = <<"{\"agent_version\":\"0.0.0-fake\",\"protocol_min\":1,\"protocol_max\":1,"
             "\"os\":\"linux\",\"arch\":\"x86_64\",\"hostname\":\"fake-host\"}">>,
    ok = gen_tcp:send(S, [<<"POST /krm/v1/hello HTTP/1.1\r\nhost: localhost\r\n">>,
                          <<"content-type: application/json\r\nconnection: close\r\n">>,
                          <<"krm-agent: 0.0.0-fake (linux; x86_64)\r\n">>,
                          <<"content-length: ">>, integer_to_binary(byte_size(Body)), <<"\r\n\r\n">>, Body]),
    recv_all(S, <<>>).

recv_all(S, Acc) ->
    case gen_tcp:recv(S, 0, 10000) of
        {ok, Data} -> recv_all(S, <<Acc/binary, Data/binary>>);
        {error, _} -> gen_tcp:close(S), Acc
    end.

wait_eof() ->
    case io:get_line("") of
        eof -> ok;
        {error, _} -> ok;
        _ -> wait_eof()
    end.
