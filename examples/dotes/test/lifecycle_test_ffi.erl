-module(lifecycle_test_ffi).
-export([lifecycle/2, workers/1, blocked_web/1, quarantine/1, quarantine_vm/1]).

%% The panic callback comes from Gleam, so this covers a real Gleam panic
%% through lifecycle.run and its external try/after, not a forged exit result.
lifecycle(Directory, Panic) ->
    lists:foreach(fun(Trap) ->
        lists:foreach(fun(Mode) ->
            lifecycle_case(Directory, Panic, Trap, Mode)
        end, [normal, panic, startup_error, child_failure])
    end, [false, true]),
    nil.

lifecycle_case(Directory, Panic, Trap, Mode) ->
    Controller = self(),
    Ref = make_ref(),
    {Caller, CallerMonitor} = spawn_monitor(fun() ->
        process_flag(trap_exit, Trap),
        {Sentinel, SentinelMonitor} = spawn_opt(fun() -> ok end, [link, monitor]),
        normal = down(SentinelMonitor, Sentinel),
        self() ! {unrelated, Ref},
        {messages, Before} = process_info(self(), messages),
        Output = store_test_ffi:capture_output(fun() ->
            'dotes@lifecycle':run(Directory, fun(Store) ->
                Lifecycle = self(),
                Ready = make_ref(),
                Helper = spawn_link(fun() ->
                    process_flag(trap_exit, true),
                    Lifecycle ! {Ready, self()},
                    receive
                        {'EXIT', Lifecycle, shutdown} ->
                            Controller ! {Ref, helper_stopping, self()},
                            receive release -> ok end
                    end
                end),
                receive {Ready, Helper} -> ok end,
                Child = spawn_link(fun() ->
                    receive
                        finish -> ok;
                        fail -> error(lifecycle_main_child_failed)
                    end
                end),
                %% Observe only a genuine Store returned to startup. The
                %% production owner is intentionally not an OTP sys process.
                Owner = element(2, Store),
                Controller ! {Ref, started, Lifecycle, Owner, Helper, Child},
                %% The controller must own both suspension and resumption.
                %% Do not return or panic until it has installed its monitors.
                receive {Ref, continue} -> ok end,
                case Mode of
                    panic -> Panic(), error(panic_callback_returned);
                    startup_error -> {error, <<"startup refused">>};
                    _ -> {ok, Child}
                end
            end)
        end),
        {trap_exit, Trap} = process_info(self(), trap_exit),
        {messages, Before} = process_info(self(), messages),
        %% run must have released the real store before returning, without a
        %% retry, parent death, forced unlock, or opaque-handle construction.
        {ok, Reopened} = 'dotes@store':open_in(Directory),
        {ok, nil} = 'dotes@store':close(Reopened),
        Controller ! {Ref, completed, Output}
    end),
    {Lifecycle, Owner, Helper, Child} = receive
        {Ref, started, L, O, H, C} -> {L, O, H, C};
        {'DOWN', CallerMonitor, process, Caller, Early} ->
            error({lifecycle_start_failed, Mode, Early})
    after 5000 -> error(lifecycle_start_timeout)
    end,
    LifecycleMonitor = monitor(process, Lifecycle),
    HelperMonitor = monitor(process, Helper),
    ChildMonitor = monitor(process, Child),
    try
        true = erlang:suspend_process(Owner),
        Lifecycle ! {Ref, continue},
        case Mode of
            normal ->
                await_monitor(Lifecycle, Child, deadline()),
                Child ! finish;
            child_failure ->
                await_monitor(Lifecycle, Child, deadline()),
                Child ! fail;
            _ -> ok
        end,
        %% Store.close has actually queued its request, while cleanup cannot
        %% progress. A mere sleep before returning would not pass this test.
        nil = store_test_ffi:await_queued(Owner),
        true = is_process_alive(Lifecycle),
        assert_pending(Ref, CallerMonitor, Caller),
        receive {Ref, helper_stopping, Helper} ->
            error(helper_stopped_before_store_close)
        after 0 -> ok end,
        true = erlang:resume_process(Owner),
        receive {Ref, helper_stopping, Helper} -> ok
        after 5000 -> error(owned_helper_not_signalled)
        end,
        true = is_process_alive(Lifecycle),
        assert_pending(Ref, CallerMonitor, Caller),
        %% Cleanup is now complete, but run must still join the trapping helper.
        Helper ! release,
        Output = receive
            {Ref, completed, Text} -> Text;
            {'DOWN', CallerMonitor, process, Caller, Failure} ->
                error({lifecycle_caller_failed, Mode, Failure})
        after 5000 -> error(lifecycle_completion_timeout)
        end,
        normal = down(CallerMonitor, Caller),
        LifecycleReason = down(LifecycleMonitor, Lifecycle),
        case Mode of
            panic ->
                %% The original exception and stack reach the process monitor.
                {_, [_ | _]} = LifecycleReason,
                contains(Output, <<"The dotes application lifecycle stopped unexpectedly.">>);
            startup_error ->
                normal = LifecycleReason,
                contains(Output, <<"startup refused">>);
            child_failure ->
                normal = LifecycleReason,
                contains(Output, <<"The dotes application stopped unexpectedly.">>);
            normal ->
                normal = LifecycleReason,
                <<>> = Output
        end,
        normal = down(HelperMonitor, Helper),
        _ = down(ChildMonitor, Child),
        ok
    after
        resume_if_suspended(Owner),
        Lifecycle ! {Ref, continue},
        Helper ! release,
        exit(Child, kill),
        exit(Caller, kill),
        demonitor(CallerMonitor, [flush]),
        demonitor(LifecycleMonitor, [flush]),
        demonitor(HelperMonitor, [flush]),
        demonitor(ChildMonitor, [flush])
    end.

assert_pending(Ref, Monitor, Caller) ->
    receive
        {Ref, completed, Output} -> error({lifecycle_returned_early, Output});
        {'DOWN', Monitor, process, Caller, Reason} ->
            error({lifecycle_caller_stopped_early, Reason})
    after 0 -> ok
    end.

workers(Panic) ->
    lists:foreach(fun(Reason) -> owned_worker_case(Reason) end,
                  [normal, shutdown, killed_by_test]),
    lists:foreach(fun ordered_worker_case/1, [complete, owner_death]),
    %% A callback failure must retain ordinary link propagation. The component
    %% must not start trapping exits just to own a blocking callback.
    Controller = self(),
    Ref = make_ref(),
    {Owner, Monitor} = spawn_monitor(fun() ->
        nil = 'dotes@lifecycle':spawn_worker(fun() ->
            Controller ! {Ref, failing_worker, self()},
            receive proceed -> Panic() end
        end),
        receive never -> ok end
    end),
    Worker = receive {Ref, failing_worker, Pid} -> Pid
    after 5000 -> error(failing_worker_not_started) end,
    Guardian = guardian(Worker, Owner),
    WorkerMonitor = monitor(process, Worker),
    GuardianMonitor = monitor(process, Guardian),
    try
        Worker ! proceed,
        {_, [_ | _]} = down(Monitor, Owner),
        {_, [_ | _]} = down(WorkerMonitor, Worker),
        _ = down(GuardianMonitor, Guardian)
    after
        exit(Owner, kill),
        exit(Worker, kill),
        demonitor(Monitor, [flush]),
        demonitor(WorkerMonitor, [flush]),
        demonitor(GuardianMonitor, [flush])
    end,
    nil.

ordered_worker_case(Mode) ->
    Controller = self(),
    Ref = make_ref(),
    {Owner, OwnerMonitor} = spawn_monitor(fun() ->
        nil = 'dotes@lifecycle':spawn_worker(fun() ->
            Controller ! {Ref, first_started, self()},
            receive release -> Controller ! {Ref, first_completed}, nil end
        end),
        receive {Ref, enqueue_second} -> ok end,
        {links, Before} = process_info(self(), links),
        nil = 'dotes@lifecycle':spawn_worker(fun() ->
            Controller ! {Ref, second_started, self()},
            receive release -> nil end
        end),
        {links, After} = process_info(self(), links),
        [Second] = After -- Before,
        Controller ! {Ref, queued, Second},
        %% Tail storage is one private Pid, not a growing list of callbacks.
        {dictionary, Dictionary} = process_info(self(), dictionary),
        [{{dotes_lifecycle_ffi, worker_tail}, Second}] =
            [{K, V} || {K = {dotes_lifecycle_ffi, _}, V} <- Dictionary],
        receive {Ref, ping} -> Controller ! {Ref, responsive} end,
        receive stop -> ok end
    end),
    First = receive {Ref, first_started, F} -> F
    after 5000 -> error(first_ordered_worker_not_started) end,
    Owner ! {Ref, enqueue_second},
    Second = receive {Ref, queued, S} -> S
    after 5000 -> error(second_ordered_worker_not_queued) end,
    try
        %% Deterministic proof of waiting: don't merely hope the scheduler has
        %% given an incorrectly concurrent second callback enough time to run.
        await_monitor(Second, First, deadline()),
        receive {Ref, second_started, Second} ->
            error(second_callback_overtook_first)
        after 0 -> ok end,
        Guardians = [guardian(Pid, Owner) || Pid <- [First, Second]],
        [FirstGuardian, SecondGuardian] = Guardians,
        Monitors = [{P, monitor(process, P)} || P <- [First, Second] ++ Guardians],
        try
            Owner ! {Ref, ping},
            receive {Ref, responsive} -> ok
            after 1000 -> error(ordered_worker_blocked_owner) end,
            case Mode of
                complete ->
                    First ! release,
                    receive {Ref, first_completed} -> ok
                    after 5000 -> error(first_callback_not_completed) end,
                    receive {Ref, second_started, Second} -> ok
                    after 5000 -> error(second_callback_not_started) end,
                    false = is_process_alive(First),
                    Second ! release,
                    lists:foreach(fun(P) ->
                        normal = down(proplists:get_value(P, Monitors), P)
                    end, [First, Second, FirstGuardian, SecondGuardian]),
                    Owner ! stop,
                    normal = down(OwnerMonitor, Owner);
                owner_death ->
                    Owner ! stop,
                    normal = down(OwnerMonitor, Owner),
                    lists:foreach(fun({P, M}) -> _ = down(M, P) end, Monitors),
                    First ! release,
                    Second ! release,
                    receive
                        {Ref, second_started, Second} ->
                            error(queued_callback_ran_after_owner_exit);
                        {Ref, first_completed} ->
                            error(blocked_callback_ran_after_owner_exit)
                    after 0 -> ok end
            end
        after
            lists:foreach(fun({_, M}) -> demonitor(M, [flush]) end, Monitors)
        end
    after
        exit(Owner, kill),
        exit(First, kill),
        exit(Second, kill),
        demonitor(OwnerMonitor, [flush])
    end.

owned_worker_case(Reason) ->
    Controller = self(),
    Ref = make_ref(),
    {Owner, OwnerMonitor} = spawn_monitor(fun() ->
        {trap_exit, false} = process_info(self(), trap_exit),
        self() ! {sentinel, Ref},
        {messages, Before} = process_info(self(), messages),
        nil = 'dotes@lifecycle':spawn_worker(fun() ->
            Controller ! {Ref, blocked_worker, self()},
            receive release -> Controller ! {Ref, dispatched}, nil end
        end),
        {trap_exit, false} = process_info(self(), trap_exit),
        {messages, Before} = process_info(self(), messages),
        receive
            {ping, Ref} -> Controller ! {Ref, responsive}
        end,
        receive stop -> exit(Reason) end
    end),
    Worker = receive {Ref, blocked_worker, Pid} -> Pid
    after 5000 -> error(worker_not_started) end,
    Guardian = guardian(Worker, Owner),
    WorkerMonitor = monitor(process, Worker),
    GuardianMonitor = monitor(process, Guardian),
    try
        Owner ! {ping, Ref},
        receive {Ref, responsive} -> ok
        after 1000 -> error(worker_blocked_owner) end,
        Owner ! stop,
        Reason = down(OwnerMonitor, Owner),
        _ = down(WorkerMonitor, Worker),
        _ = down(GuardianMonitor, Guardian),
        Worker ! release,
        receive {Ref, dispatched} -> error(dispatch_after_owner_exit)
        after 0 -> ok end
    after
        exit(Owner, kill),
        exit(Worker, kill),
        demonitor(OwnerMonitor, [flush]),
        demonitor(WorkerMonitor, [flush]),
        demonitor(GuardianMonitor, [flush])
    end.

guardian(Worker, Owner) ->
    {links, Links} = process_info(Worker, links),
    [Guardian] = Links -- [Owner],
    true = is_pid(Guardian),
    {monitors, Monitors} = process_info(Guardian, monitors),
    true = lists:member({process, Owner}, Monitors),
    true = lists:member({process, Worker}, Monitors),
    Guardian.

%% Accept the real Store from Gleam's with_store helper. Do not construct or
%% replace any Store, table handle, native lock, web effect, or Lustre runtime.
blocked_web(Store) ->
    Owner = element(2, Store),
    {ok, Id} = 'dotes@store':create_note(Store, <<"blocked">>, <<"before">>),
    true = erlang:suspend_process(Owner),
    try
        {ok, {Socket, _Selector}} = 'dotes@web':init_socket(Store),
        Component = element(2, Socket),
        Pid = 'lustre@server_component':pid(Component),
        ComponentMonitor = monitor(process, Pid),
        try
            %% Initial list plus detail, create, update, toggle, and delete:
            %% all six actual effect.from closures schedule owned workers.
            %% Only the first enters the store; the rest wait for predecessors.
            Messages = [
                {go_to_detail, Id},
                go_to_create,
                {title_changed, <<"queued">>},
                {body_changed, <<"created">>},
                submit_create,
                {go_to_edit, Id},
                {body_changed, <<"updated">>},
                {submit_edit, Id},
                {tag_changed, <<"tag">>},
                {submit_toggle_tag, Id},
                {ask_delete, Id},
                {confirm_delete_note, Id}
            ],
            lists:foreach(fun(Message) ->
                nil = lustre:send(Component, lustre:dispatch(Message))
            end, Messages),
            Workers = blocked_workers(Pid, Owner, 6, deadline()),
            Guardians = [guardian(Worker, Pid) || Worker <- Workers],
            Monitors = [{P, monitor(process, P)} || P <- Workers ++ Guardians],
            try
                %% Navigation and input must still run while all effects are
                %% blocked. sys:get_state is also a bounded OTP loop probe.
                lists:foreach(fun(Message) ->
                    nil = lustre:send(Component, lustre:dispatch(Message))
                end, [go_to_create, {title_changed, <<"responsive title">>},
                      {body_changed, <<"responsive body">>}]),
                State = sys:get_state(Pid, 1000),
                %% Lustre 5.6 State.model is field 4. Dotes Model fields follow
                %% the source declaration; inspection is test-only.
                state = element(1, State),
                Model = element(5, State),
                model = element(1, Model),
                note_create = element(5, Model),
                <<"responsive title">> = element(12, Model),
                <<"responsive body">> = element(13, Model),
                nil = 'dotes@web':close_socket(Socket),
                normal = down(ComponentMonitor, Pid),
                lists:foreach(fun({P, M}) -> _ = down(M, P) end, Monitors),
                %% Shutdown and all owned worker/guardian exits precede release
                %% of the store. A resumed callback cannot dispatch afterward.
                {status, suspended} = process_info(Owner, status)
            after
                lists:foreach(fun({_, M}) -> demonitor(M, [flush]) end, Monitors)
            end
        after
            nil = 'dotes@web':close_socket(Socket),
            demonitor(ComponentMonitor, [flush]),
            %% Failure cleanup affects only this component, never the store.
            %% Do not propagate this fixture's shutdown back to its caller.
            unlink(Pid),
            exit(Pid, shutdown),
            drain_subject(element(3, Socket))
        end
    after
        resume_if_suspended(Owner)
    end,
    %% Only the initial read reached the store. Queued mutation callbacks must
    %% not start after component shutdown. The shared store stays usable.
    {ok, _} = 'dotes@store':list_notes(Store),
    {ok, {note, <<"blocked">>, <<"before">>, _}} =
        'dotes@store':get_note(Store, Id),
    {ok, []} = 'dotes@store':get_tags(Store, Id),
    {ok, Fresh} = 'dotes@store':create_note(Store, <<"still usable">>, <<"body">>),
    {ok, {note, <<"still usable">>, <<"body">>, _}} =
        'dotes@store':get_note(Store, Fresh),
    nil.

blocked_workers(Component, Owner, Count, Deadline) ->
    {links, Links} = process_info(Component, links),
    Workers = [Pid || Pid <- Links, is_pid(Pid), Pid =/= self()],
    Waits = lists:flatmap(fun(Worker) ->
        case process_info(Worker, monitors) of
            {monitors, [{process, Target}]} -> [{Worker, Target}];
            _ -> []
        end
    end, Workers),
    Ready = length(Workers) =:= Count andalso length(Waits) =:= Count
        andalso complete_worker_chain(Owner, Waits),
    case Ready of
        true -> Workers;
        false ->
            before_deadline(Deadline, web_effects_not_blocked_in_store),
            receive after 1 ->
                blocked_workers(Component, Owner, Count, Deadline)
            end
    end.

complete_worker_chain(_Predecessor, []) -> true;
complete_worker_chain(Predecessor, Waits) ->
    case lists:partition(fun({_, Target}) -> Target =:= Predecessor end, Waits) of
        {[{Worker, Predecessor}], Rest} -> complete_worker_chain(Worker, Rest);
        _ -> false
    end.

drain_subject({subject, _, Tag}) ->
    receive {Tag, _} -> drain_subject({subject, self(), Tag})
    after 0 -> ok end.

%% Only fault injection needs a disposable VM. Reuse the existing close fault
%% fixture, including its genuine native/session quarantine behavior.
quarantine(Directory) ->
    Path = filename:absname(Directory),
    Erl = filename:join([code:root_dir(), "bin", "erl"]),
    Paths = [filename:absname(P) || P <- code:get_path(), filelib:is_dir(P)],
    Eval = lists:flatten(io_lib:format("lifecycle_test_ffi:quarantine_vm(~w).", [Path])),
    Port = open_port({spawn_executable, Erl},
        [binary, exit_status, use_stdio, stderr_to_stdout, {line, 4096},
         {env, [{"ERL_CRASH_DUMP_SECONDS", "0"}]},
         {args, ["+S", "2:2", "+A", "1", "-noshell", "-pa"] ++ Paths ++
                ["-eval", Eval]}]),
    try
        vm_exit(Port, [], erlang:monotonic_time(millisecond) + 15000),
        nil
    after
        %% Do not remove sidecars until OS-process exit is confirmed.
        ensure_vm_exit(Port),
        case file:del_dir_r(Path) of
            ok -> ok;
            {error, enoent} -> ok;
            Error -> error({fixture_cleanup_failed, Path, Error})
        end
    end.

quarantine_vm(Directory) ->
    nil = store_test_ffi:install(cleanup_failures),
    Output = store_test_ffi:capture_output(fun() ->
        'dotes@lifecycle':run(Directory, fun(_Store) ->
            {error, <<"startup refused">>}
        end)
    end),
    contains(Output, <<"startup refused">>),
    contains(Output, <<"Error closing store:">>),
    contains(Output, <<"history:">>),
    contains(Output, <<"tags:">>),
    [<<"history.dets">>, <<"tags.dets">>, <<"notes.dets">>, <<"counter.dets">>] =
        store_test_ffi:close_attempts(),
    %% A successful return must not mean quarantined ownership was released.
    {error, {sessions, [{session_issue, tags, {acquisition_failed, busy}}]}} =
        'dotes@store':open_in(Directory),
    [<<"notes.dets">>, <<"counter.dets">>] = store_test_ffi:close_attempts(),
    erlang:halt(0).

vm_exit(Port, Logs, Deadline) ->
    receive
        {Port, {exit_status, 0}} -> ok;
        {Port, {exit_status, Status}} ->
            error({quarantine_vm_failed, Status, lists:reverse(Logs)});
        {Port, {data, Line}} -> vm_exit(Port, [Line | Logs], Deadline)
    after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
        error({quarantine_vm_timeout, lists:reverse(Logs)})
    end.

ensure_vm_exit(Port) ->
    case erlang:port_info(Port, os_pid) of
        undefined -> ok;
        {os_pid, Pid} ->
            %% This is the one OS child owned by this test, not a name-based
            %% process kill. Match the repository's existing disposable VMs.
            Killer = open_port({spawn_executable, os:find_executable("kill")},
                [exit_status, {args, ["-KILL", integer_to_list(Pid)]}]),
            receive {Killer, {exit_status, 0}} -> ok
            after 5000 -> error(quarantine_vm_kill_failed) end,
            receive {Port, {exit_status, _}} -> ok
            after 5000 -> error(quarantine_vm_exit_unconfirmed) end
    end.

resume_if_suspended(Pid) ->
    case process_info(Pid, status) of
        {status, suspended} -> true = erlang:resume_process(Pid);
        _ -> ok
    end.

down(Monitor, Pid) ->
    receive {'DOWN', Monitor, process, Pid, Reason} -> Reason
    after 5000 -> error({process_did_not_stop, Pid}) end.

contains(Output, Expected) ->
    true = binary:match(Output, Expected) =/= nomatch.

deadline() -> erlang:monotonic_time(millisecond) + 5000.

before_deadline(Deadline, Reason) ->
    case erlang:monotonic_time(millisecond) < Deadline of
        true -> ok;
        false -> error(Reason)
    end.

await_monitor(Watcher, Child, Deadline) ->
    {monitors, Monitors} = process_info(Watcher, monitors),
    case lists:member({process, Child}, Monitors) of
        true -> ok;
        false ->
            before_deadline(Deadline, main_child_monitor_not_installed),
            receive after 1 -> await_monitor(Watcher, Child, Deadline) end
    end.
