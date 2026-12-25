%% Stands in for `rex`, prints every call it gets and hands it on. Read as one -eval argument, so no double quotes.
Real = whereis(rex),
unregister(rex),
Loop = fun(F) ->
    receive
        {'$gen_call', _, {Kind, M, Fun, A, _}} = Msg ->
            io:format('CALL ~w ~w:~w ~0p~n', [Kind, M, Fun, A]),
            Real ! Msg;
        Msg ->
            io:format('OTHER ~0p~n', [Msg]),
            Real ! Msg
    end,
    F(F)
end,
Me = self(),
register(rex, spawn(fun() ->
    ets:new(krm_big_table, [named_table, public]),
    ets:insert(krm_big_table, [{N, lists:seq(1, 50)} || N <- lists:seq(1, 5000)]),
    Me ! ready,
    Loop(Loop)
end)),
receive ready -> io:format('READY~n') end.
