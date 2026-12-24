-module(lifetime_startup_test_ffi).
-export([cold_start/0, caller_death/0, normalization/0, fixture/1, measure/0]).

%% These Nil-returning bridges are exercised from Gleam. All irreversible
%% service failures and supervisor manipulation stay in disposable OS VMs.
cold_start() -> isolated(cold_start).
caller_death() -> isolated(caller_death).
normalization() -> isolated(normalization).

isolated(Scenario) ->
    exclusive_vm_test_ffi:with_poisoned_path(fun() ->
        Eval = lists:flatten(io_lib:format(
            "try lifetime_startup_test_ffi:fixture(~p), halt() "
            "catch C:R:S -> io:format(\"~~p:~~p~~n~~p~~n\", [C,R,S]), halt(1) end.",
            [Scenario])),
        Args = ["+S", "2", "+A", "1", "-noshell", "-pa"] ++ code:get_path() ++
            ["-eval", Eval],
        Port = open_port({spawn_executable, exclusive_vm_test_ffi:erl_executable()},
                        [binary, exit_status, stderr_to_stdout, {args, Args}]),
        try await_vm(Port, <<>>, erlang:monotonic_time(millisecond) + 20000)
        after
            try port_close(Port) catch error:badarg -> ok end
        end
    end).

await_vm(Port, Output, Deadline) ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, Data}} ->
            await_vm(Port, <<Output/binary, Data/binary>>, Deadline);
        {Port, {exit_status, 0}} ->
            true = binary:match(Output, <<"lifetime_startup_ok">>) =/= nomatch,
            nil;
        {Port, {exit_status, Code}} ->
            error({lifetime_startup_fixture_failed, Code, Output})
    after Remaining -> error({lifetime_startup_fixture_timeout, Output})
    end.

fixture(Scenario) ->
    {Watchdog, Ref} = spawn_monitor(fun() ->
        timer:sleep(15000), erlang:halt(99)
    end),
    try
        undefined = persistent_term:get(slate_dets_lifetime, undefined),
        case Scenario of
            cold_start -> concurrent_cold_start(), service_loss();
            caller_death -> starting_caller_death();
            normalization -> startup_errors()
        end,
        io:format("lifetime_startup_ok~n"),
        nil
    after cleanup(Watchdog, Ref)
    end.

concurrent_cold_start() ->
    Sup = whereis(kernel_safe_sup),
    ok = sys:suspend(Sup),
    Parent = self(),
    Workers = [spawn_monitor(fun() ->
        error = slate_dets_lifetime:find("test_lifetime_cold_" ++ integer_to_list(I)),
        Parent ! {started, self()}
    end) || I <- lists:seq(1, 24)],
    try
        %% All 24 callers actually observed undefined and queued startup,
        %% rather than measuring warm calls that happened to run later.
        [await_start(Sup, Pid) || {Pid, _} <- Workers],
        undefined = persistent_term:get(slate_dets_lifetime, undefined),
        ok = sys:resume(Sup),
        [receive {started, Pid} -> ok
         after 5000 -> error({cold_start_timeout, Pid})
         end || {Pid, _} <- Workers],
        Server = whereis(slate_dets_lifetime),
        true = is_pid(Server),
        Server = persistent_term:get(slate_dets_lifetime),
        {slate_dets_lifetime, Server, worker, [slate_dets_lifetime]} =
            lists:keyfind(slate_dets_lifetime, 1,
                          supervisor:which_children(Sup)),
        {ok, #{restart := temporary}} =
            supervisor:get_childspec(Sup, slate_dets_lifetime),
        {links, [Sup]} = process_info(Server, links),
        {monitors, []} = process_info(Server, monitors),
        {state, Empty, Empty, Empty, Empty, Empty} = sys:get_state(Server),
        0 = map_size(Empty)
    after
        ok = sys:resume(Sup),
        [cleanup(Pid, Ref) || {Pid, Ref} <- Workers]
    end.

starting_caller_death() ->
    Sup = whereis(kernel_safe_sup),
    ok = sys:suspend(Sup),
    {Pid, Ref} = spawn_monitor(fun() -> slate_dets_lifetime:find("test_lifetime_cold") end),
    try
        %% Kill the ONLY caller after its real start_child is enqueued.
        %% No surviving caller may publish a missing marker on its behalf.
        await_start(Sup, Pid),
        exit(Pid, kill),
        down(Pid, Ref),
        ok = sys:resume(Sup),
        %% This call is queued after the dead caller's request: init has acked.
        {slate_dets_lifetime, Server, worker, _} =
            lists:keyfind(slate_dets_lifetime, 1,
                          supervisor:which_children(Sup)),
        Server = persistent_term:get(slate_dets_lifetime),
        {links, [Sup]} = process_info(Server, links),
        {monitors, []} = process_info(Server, monitors),
        error = slate_dets_lifetime:find("test_lifetime_cold")
    after
        ok = sys:resume(Sup),
        demonitor(Ref, [flush]),
        join_if_alive(Pid)
    end.

service_loss() ->
    Server = whereis(slate_dets_lifetime),
    Sup = whereis(kernel_safe_sup),
    Path = filename:absname("test_lifetime_reserved_" ++
        integer_to_list(erlang:unique_integer([positive, monotonic]))),
    %% Retain real reservation evidence when the generation is lost.
    {ok, Token, reserved_name, []} =
        slate_dets_lifetime:begin_open(Path, reserved_name),
    ok = slate_dets_lifetime:opened(Token, self()),
    {ok, reserved_name} = slate_dets_lifetime:find(Path),
    ok = sys:suspend(Server),
    Parent = self(),
    Workers = [spawn_monitor(fun() ->
        assert_unavailable(fun() -> slate_dets_lifetime:find(Path) end),
        Parent ! {failed_closed, self()}
    end) || _ <- lists:seq(1, 24)],
    try
        [await_call(Server, Pid, {find, Path, none}) || {Pid, _} <- Workers],
        ok = sys:suspend(Sup),
        Ref = monitor(process, Server),
        exit(Server, kill),
        down(Server, Ref),
        %% Place a real stale start_child AFTER the queued child EXIT. This is
        %% a caller that read undefined before startup but was delayed until
        %% after the temporary child was removed. No marker-aware shortcut.
        await(fun() ->
            {messages, Messages} = process_info(Sup, messages),
            lists:member({'EXIT', Server, killed}, Messages)
        end),
        Stale = spawn_monitor(fun() ->
            {error, {{slate_dets_lifetime_already_started, Server}, _}} =
                supervisor:start_child(Sup, child()),
            Parent ! {stale_rejected, self()}
        end),
        try
            await_start(Sup, element(1, Stale)),
            ok = sys:resume(Sup),
            receive {stale_rejected, Pid} when Pid =:= element(1, Stale) -> ok
            after 5000 -> error(stale_start_not_rejected)
            end,
            [receive {failed_closed, Pid} -> ok
             after 5000 -> error({service_loss_timeout, Pid})
             end || {Pid, _} <- Workers],
            assert_unavailable(fun() ->
                slate_dets_lifetime:begin_open(Path, replacement_name)
            end),
            Server = persistent_term:get(slate_dets_lifetime),
            undefined = whereis(slate_dets_lifetime),
            false = lists:keymember(slate_dets_lifetime, 1,
                                    supervisor:which_children(Sup))
        after
            ok = sys:resume(Sup),
            cleanup(element(1, Stale), element(2, Stale))
        end
    after
        ok = sys:resume(Sup),
        [cleanup(Pid, Ref0) || {Pid, Ref0} <- Workers]
    end.

startup_errors() ->
    %% Do not kill kernel_safe_sup (which would kill the whole VM). Temporarily
    %% change its registration ONLY in this disposable VM; restore in after.
    Sup = whereis(kernel_safe_sup),
    true = unregister(kernel_safe_sup),
    try
        {noproc, _} = assert_unavailable(fun() ->
            slate_dets_lifetime:find("test_lifetime_cold")
        end),
        lists:foreach(fun(Mode) ->
            {Stub, Ref} = spawn_monitor(fun() ->
                receive
                    {'$gen_call', From, {start_child, _}} ->
                        case Mode of
                            exit -> exit(expected_supervisor_exit);
                            reply -> gen_server:reply(From, {error, expected_start_error})
                        end
                end
            end),
            true = register(kernel_safe_sup, Stub),
            try
                Reason = assert_unavailable(fun() ->
                    slate_dets_lifetime:find("test_lifetime_cold")
                end),
                case Mode of
                    exit -> {expected_supervisor_exit, _} = Reason;
                    reply -> expected_start_error = Reason
                end,
                undefined = persistent_term:get(slate_dets_lifetime, undefined),
                undefined = whereis(slate_dets_lifetime)
            after cleanup(Stub, Ref)
            end
        end, [exit, reply])
    after true = register(kernel_safe_sup, Sup)
    end.

assert_unavailable(Call) ->
    try Call() of
        Value -> error({unexpected_success, Value})
    catch error:{slate_dets_lifetime_unavailable, Reason} -> Reason
    end.

child() ->
    #{id => slate_dets_lifetime,
      start => {slate_dets_lifetime, start_link, []}, restart => temporary}.

await_start(Sup, Pid) ->
    await_call(Sup, Pid, {start_child, child()}).

await_call(Server, Pid, Request) ->
    await(fun() ->
        {messages, Messages} = process_info(Server, messages),
        lists:any(fun
            ({'$gen_call', {Caller, _}, {start_child, #{id := slate_dets_lifetime}}})
              when Caller =:= Pid, element(1, Request) =:= start_child -> true;
            ({'$gen_call', {Caller, _}, Actual})
              when Caller =:= Pid, Actual =:= Request -> true;
            (_) -> false
        end, Messages)
    end).

await(Check) -> await(Check, erlang:monotonic_time(millisecond) + 5000).
await(Check, Deadline) ->
    case Check() of
        true -> ok;
        false ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> timer:sleep(1), await(Check, Deadline);
                false -> error(lifetime_startup_condition_timeout)
            end
    end.

cleanup(Pid, Ref) ->
    exit(Pid, kill),
    down(Pid, Ref).

down(Pid, Ref) ->
    receive {'DOWN', Ref, process, Pid, _} -> ok
    after 5000 -> error({lifetime_startup_cleanup_timeout, Pid})
    end.

join_if_alive(Pid) ->
    Ref = monitor(process, Pid),
    cleanup(Pid, Ref).

%% Bounded manual benchmark, run in a fresh VM for each sample. Identical
%% barrier and 24 synchronous find calls for cold and warm. Each call observes
%% filename identity; neither mode opens a DETS table.
measure() ->
    undefined = persistent_term:get(slate_dets_lifetime, undefined),
    [measure(Mode) || Mode <- [cold, warm]],
    nil.

measure(Mode) ->
    Parent = self(),
    Workers = [spawn_monitor(fun() ->
        Parent ! {ready, self()},
        receive go -> ok end,
        Start = erlang:monotonic_time(microsecond),
        error = slate_dets_lifetime:find("test_lifetime_measurement"),
        Parent ! {elapsed, self(), erlang:monotonic_time(microsecond) - Start}
    end) || _ <- lists:seq(1, 24)],
    try
        [receive {ready, Pid} -> ok after 5000 -> error(measure_ready_timeout)
         end || {Pid, _} <- Workers],
        Start = erlang:monotonic_time(microsecond),
        [Pid ! go || {Pid, _} <- Workers],
        Times = [receive {elapsed, Pid, Us} -> Us
                 after 10000 -> error(measure_timeout)
                 end || {Pid, _} <- Workers],
        Total = erlang:monotonic_time(microsecond) - Start,
        Sorted = lists:sort(Times),
        io:format("~p total_us=~p median_us=~p max_us=~p~n",
                  [Mode, Total, lists:nth(12, Sorted), lists:last(Sorted)])
    after [cleanup(Pid, Ref) || {Pid, Ref} <- Workers]
    end.
