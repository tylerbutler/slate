-module(exclusive_session_test_ffi).
-export([with_trace/1, current_tracer/0, trace_is_clean/1,
         check_assertion_exception/1, raise_original/0, raise_cleanup/0,
         check_original_exception/1, with_waiting_target/2,
         with_capture_symlink/1, check_windows_path_anchoring/0,
         check_scope_cleanup_exception/0]).

%% Gleam: (Bool, fn(String, Int) -> a) -> #(a, String, String).
%% False holds A until timeout; True releases A after the first Busy response.
%% Callback must directly run one relative exclusive session, using the supplied
%% path and wait milliseconds, without spawning any other direct child.
%% Its session callback can inspect DETS's filename or read/write a sentinel.
%% The returned paths are absolute A/cache.dets and B/cache.dets.
%% Sequential only: cwd is VM-wide. No sleeps or global legacy trace patterns.
with_waiting_target(Release, Callback) when is_boolean(Release) ->
    {ok, Original} = file:get_cwd(),
    Root = filename:join(Original, "test_exclusive_wait_" ++
                         integer_to_list(erlang:unique_integer([positive]))),
    A = filename:join(Root, "a"),
    B = filename:join(Root, "b"),
    APath = filename:join(A, "cache.dets"),
    BPath = filename:join(B, "cache.dets"),
    ok = file:make_dir(Root),
    with_cleanup(fun() ->
        ok = file:make_dir(A),
        ok = file:make_dir(B),
        {ok, nil} = slate_lock_nif:ensure_loaded(),
        ok = file:set_cwd(A),
        Holder = start_hold(unicode:characters_to_binary(APath)),
        %% Trace messages live in a disposable coordinator mailbox, not in the
        %% unitest caller. The coordinator's DOWN is its sole reply channel.
        Value = with_cleanup(fun() ->
            monitored_value(fun() -> waiting_scope(Release, Callback, B, Holder) end)
        end, [fun() -> ok = file:set_cwd(Original) end,
              fun() -> stop_hold(Holder) end]),
        {Value, unicode:characters_to_binary(APath), unicode:characters_to_binary(BPath)}
    end, [fun() -> ok = file:set_cwd(Original) end,
          fun() -> delete_wait_file(APath) end,
          fun() -> delete_wait_file(APath ++ ".slate.lock") end,
          fun() -> delete_wait_file(BPath) end,
          fun() -> delete_wait_file(BPath ++ ".slate.lock") end,
          fun() -> delete_wait_dir(A) end,
          fun() -> delete_wait_dir(B) end,
          fun() -> delete_wait_dir(Root) end]).

start_hold(Path) ->
    Owner = self(),
    Ref = make_ref(),
    {Holder, Monitor} = spawn_monitor(fun() ->
        OwnerMonitor = monitor(process, Owner),
        {ok, {Token, _}} = slate_lock_nif:acquire(Path),
        with_cleanup(fun() ->
            Owner ! {Ref, self(), held},
            receive
                stop_hold -> ok;
                {'DOWN', OwnerMonitor, process, Owner, _} -> ok
            end
        end, [fun() -> {ok, nil} = slate_lock_nif:release(Token) end,
              fun() -> demonitor(OwnerMonitor, [flush]) end])
    end),
    try
        receive
            {Ref, Holder, held} -> Holder;
            {'DOWN', Monitor, process, Holder, Reason} ->
                error({waiting_hold_failed, Reason})
        end
    after
        demonitor(Monitor, [flush])
    end.

stop_hold(Holder) ->
    Monitor = monitor(process, Holder),
    Holder ! stop_hold,
    receive
        {'DOWN', Monitor, process, Holder, normal} -> ok;
        {'DOWN', Monitor, process, Holder, noproc} -> ok;
        {'DOWN', Monitor, process, Holder, Reason} ->
            error({waiting_hold_release_failed, Reason})
    end.

monitored_value(Callback) ->
    {Pid, Monitor} = spawn_monitor(fun() -> monitored_outcome(Callback) end),
    with_cleanup(fun() -> await_value(Pid, Monitor) end,
                 [fun() -> stop_waiter(Pid, Monitor) end]).

monitored_outcome(Callback) ->
    Outcome = capture_outcome(Callback),
    exit({waiting_outcome, Outcome}).

await_value(Pid, Monitor) ->
    receive
        {'DOWN', Monitor, process, Pid, Outcome} -> unpack_outcome(Outcome)
    end.

unpack_outcome({waiting_outcome, {returned, Value}}) -> Value;
unpack_outcome({waiting_outcome, {raised, Class, Reason, Stack}}) ->
    erlang:raise(Class, Reason, Stack);
unpack_outcome(Reason) -> error({waiting_process_failed, Reason}).

waiting_scope(Release, Callback, B, Holder) ->
    %% OTP 27+ sessions leave other tracers and their function patterns alone.
    Session = trace:session_create(?MODULE, self(), []),
    Wait = case Release of false -> 1000; true -> 10000 end,
    {Waiter, Monitor} = spawn_monitor(fun() ->
        receive begin_wait -> monitored_outcome(fun() -> Callback(<<"cache.dets">>, Wait) end) end
    end),
    with_cleanup(fun() ->
        1 = trace:function(Session, {slate_lock_nif, acquire, 1},
                           [{'_', [], [{return_trace}]}], [local]),
        1 = trace:process(Session, Waiter, true, [call, procs, set_on_first_spawn]),
        Waiter ! begin_wait,
        Guardian = receive
            {trace, Waiter, spawn, Child, _} -> Child;
            {'DOWN', Monitor, process, Waiter, Reason} ->
                error({waiting_session_did_not_spawn, Reason})
        after 5000 -> error(waiting_guardian_spawn_timeout)
        end,
        GuardianMonitor = monitor(process, Guardian),
        with_cleanup(fun() ->
            receive
                {trace, Guardian, return_from,
                 {slate_lock_nif, acquire, 1}, {error, busy}} -> ok;
                {'DOWN', Monitor, process, Waiter, Reason2} ->
                    error({waiting_session_finished_before_busy, Reason2})
            after 5000 -> error(waiting_guardian_busy_timeout)
            end,
            true = erlang:suspend_process(Guardian),
            with_cleanup(fun() ->
                ok = file:set_cwd(B),
                case Release of
                    false -> ok;
                    true -> stop_hold(Holder)
                end
            end, [fun() -> true = erlang:resume_process(Guardian) end]),
            receive
                {'DOWN', Monitor, process, Waiter, Outcome} -> unpack_outcome(Outcome)
            after 15000 -> error(waiting_callback_timeout)
            end
        end, [fun() -> stop_waiter(Waiter, Monitor) end,
              fun() -> stop_guardian(Guardian, GuardianMonitor) end])
    end, [fun() -> stop_waiter(Waiter, Monitor) end,
          fun() ->
            %% Covers an exception before the spawn event was consumed. Once
            %% the waiter is dead, no further child can escape cleanup.
            Delivered = trace:delivered(Session, Waiter),
            receive {trace_delivered, Waiter, Delivered} -> ok
            after 5000 -> error(waiting_trace_delivery_timeout)
            end
          end,
          fun() -> cleanup_waiter_children(Waiter) end,
          fun() -> trace:session_destroy(Session) end]).

stop_waiter(Waiter, Monitor) ->
    Shutdown = monitor(process, Waiter),
    exit(Waiter, kill),
    receive {'DOWN', Shutdown, process, Waiter, _} -> ok end,
    demonitor(Monitor, [flush]).

stop_guardian(Guardian, Monitor) ->
    %% Owner death lets the real protocol close DETS and release its lock first.
    with_cleanup(fun() ->
        receive
            {'DOWN', Monitor, process, Guardian, _} -> ok
        after 5000 ->
            exit(Guardian, kill),
            receive {'DOWN', Monitor, process, Guardian, _} -> ok end,
            error(waiting_guardian_cleanup_timeout)
        end
    end, [fun() -> demonitor(Monitor, [flush]) end]).

cleanup_waiter_children(Waiter) ->
    Children = collect_waiter_children(Waiter, []),
    with_cleanup(fun() -> ok end,
                 [fun() -> stop_guardian(Child, monitor(process, Child)) end
                  || Child <- Children]).

collect_waiter_children(Waiter, Children) ->
    receive
        {trace, Waiter, spawn, Child, _} ->
            collect_waiter_children(Waiter, [Child | Children])
    after 0 -> Children
    end.

delete_wait_file(Path) ->
    case file:delete(Path) of
        ok -> ok;
        {error, enoent} -> ok;
        {error, Reason} -> error({waiting_file_cleanup_failed, Path, Reason})
    end.

delete_wait_dir(Path) ->
    case file:del_dir(Path) of
        ok -> ok;
        {error, enoent} -> ok;
        {error, Reason} -> error({waiting_directory_cleanup_failed, Path, Reason})
    end.

%% Gleam: (fn(String, String) -> a) -> a.
%% Creates root/link -> root/target/child and invokes Callback with the relative
%% "link/../cache.dets" and its correct absolute target. No native resolve call
%% is involved. Symlink creation failures remain explicit test failures.
with_capture_symlink(Callback) ->
    with_capture_symlink(Callback, []).

with_capture_symlink(Callback, ExtraCleanup) ->
    {ok, Original} = file:get_cwd(),
    Root = filename:join(Original, "test_exclusive_capture_" ++
                         integer_to_list(erlang:unique_integer([positive]))),
    Target = filename:join(Root, "target"),
    Child = filename:join(Target, "child"),
    Link = filename:join(Root, "link"),
    Path = filename:join(Target, "cache.dets"),
    WrongPath = filename:join(Root, "cache.dets"),
    ok = file:make_dir(Root),
    with_cleanup(fun() ->
        ok = file:make_dir(Target),
        ok = file:make_dir(Child),
        ok = file:make_symlink(Child, Link),
        ok = file:set_cwd(Root),
        Callback(<<"link/../cache.dets">>, unicode:characters_to_binary(Path))
    end, [fun() -> ok = file:set_cwd(Original) end] ++ ExtraCleanup ++ [
        fun() -> delete_wait_file(Path) end,
        fun() -> delete_wait_file(Path ++ ".slate.lock") end,
        %% A regressed lexical collapse may have written here. Delete only the
        %% two explicitly named test artifacts, so that failure still cleans up.
        fun() -> delete_wait_file(WrongPath) end,
        fun() -> delete_wait_file(WrongPath ++ ".slate.lock") end,
        %% Remove only this directory symlink, never follow it recursively.
        fun() -> case os:type() of
            {win32, _} -> delete_wait_dir(Link);
            _ -> delete_wait_file(Link)
        end end,
        fun() -> delete_wait_dir(Child) end,
        fun() -> delete_wait_dir(Target) end,
        fun() -> delete_wait_dir(Root) end]).

%% Capture before cleanup, attempt every owned action, and never replace the
%% original class/reason/stack. Cleanup exceptions surface only on success.
with_cleanup(Callback, Actions) ->
    Outcome = capture_outcome(Callback),
    Failures = lists:filtermap(fun(Action) ->
        case capture_outcome(Action) of
            {returned, _} -> false;
            {raised, Class, Reason, Stack} ->
                logger:error("Exclusive test cleanup failed (~p): ~p", [Class, Reason]),
                {true, {raised, Class, Reason, Stack}}
        end
    end, Actions),
    case {Outcome, Failures} of
        {{returned, Value}, []} -> Value;
        {{returned, _}, [Failure | _]} -> restore_outcome(Failure);
        {{raised, _, _, _}, _} -> restore_outcome(Outcome)
    end.

capture_outcome(Callback) ->
    try {returned, Callback()}
    catch Class:Reason:Stack -> {raised, Class, Reason, Stack}
    end.

restore_outcome({raised, Class, Reason, Stack}) ->
    erlang:raise(Class, Reason, Stack).

%% Gleam: fn() -> Bool. Exercise the actual symlink fixture and filesystem
%% teardown, injecting one cleanup failure followed by an observable action.
check_scope_cleanup_exception() ->
    {ok, Original} = file:get_cwd(),
    Ref = make_ref(),
    Owner = self(),
    Cleanup = [fun raise_cleanup/0,
               fun() ->
                   {ok, Original} = file:get_cwd(),
                   Owner ! {Ref, cleanup_attempted}
               end],
    Preserved = check_original_exception(fun() ->
        with_capture_symlink(fun(_, _) ->
            {ok, Root} = file:get_cwd(),
            Owner ! {Ref, root, Root},
            raise_original()
        end, Cleanup)
    end),
    Root = receive {Ref, root, Directory} -> Directory end,
    Attempted = receive {Ref, cleanup_attempted} -> true after 0 -> false end,
    %% A successful callback must instead expose the cleanup exception, still
    %% running the later actions and deleting its entire fixture.
    CleanupRaised = try
        with_capture_symlink(fun(_, _) ->
            {ok, SuccessRoot} = file:get_cwd(),
            Owner ! {Ref, root, SuccessRoot},
            returned_value
        end, Cleanup),
        false
    catch throw:different_cleanup_exception -> true
    end,
    SuccessRoot = receive {Ref, root, SuccessDirectory} -> SuccessDirectory end,
    SuccessAttempted = receive {Ref, cleanup_attempted} -> true after 0 -> false end,
    %% Root deletion proves all later filesystem actions ran after the failure.
    Preserved andalso Attempted andalso CleanupRaised andalso SuccessAttempted
        andalso file:read_file_info(Root) =:= {error, enoent}
        andalso file:read_file_info(SuccessRoot) =:= {error, enoent}.

%% Gleam: fn() -> Bool. Explicit Windows cases exercise production code on Unix.
check_windows_path_anchoring() ->
    Suffix = <<"link/../cache.dets">>,
    Cases = [
        {<<"/", Suffix/binary>>, <<"C:/work">>, <<"C:/", Suffix/binary>>},
        {<<"\\", Suffix/binary>>, <<"C:\\work">>, <<"C:/", Suffix/binary>>},
        {<<"/", Suffix/binary>>, <<"//server/share/work">>,
         <<"//server/share/", Suffix/binary>>},
        {<<"\\", Suffix/binary>>, <<"\\\\server\\share\\work">>,
         <<"//server/share/", Suffix/binary>>},
        {<<"c:", Suffix/binary>>, <<"C:\\work\\">>, <<"C:\\work\\", Suffix/binary>>},
        {<<"C:", Suffix/binary>>, <<"C:/work">>, <<"C:/work/", Suffix/binary>>}
    ],
    Anchored = lists:all(fun({Path, Cwd, Expected}) ->
        slate_exclusive_table_ffi:capture_volume_path(Path, Cwd) =:= {ok, Expected}
    end, Cases),
    Rejected = lists:all(fun(Cwd) ->
        lists:all(fun(Path) ->
            case slate_exclusive_table_ffi:capture_volume_path(Path, Cwd) of
                {error, {os_failure, {file_error_context, {some, Path}, Reason}}}
                  when is_binary(Reason) -> true;
                _ -> false
            end
        end, [<<"/", Suffix/binary>>, <<"C:", Suffix/binary>>])
    end, [<<"\\\\?\\C:\\work">>, <<"\\\\?\\UNC\\server\\share\\work">>,
          <<"\\\\.\\C:\\work">>, <<"\\??\\C:\\work">>,
          <<"//?/C:/work">>, <<"//./C:/work">>, <<"//server">>]),
    Anchored andalso Rejected.

%% This test-only scope owns the caller's legacy trace flags. Do not replace
%% another tracer (or allow nested scopes). Callback values stay in the caller.
with_trace(Callback) ->
    Caller = self(),
    {flags, []} = erlang:trace_info(Caller, flags),
    {Tracer, Monitor} = spawn_monitor(fun() ->
        OwnerMonitor = monitor(process, Caller),
        trace_loop(Caller, OwnerMonitor, none, true)
    end),
    Outcome = try
        1 = erlang:trace(Caller, true, [send, 'receive', {tracer, Tracer}]),
        Value = Callback(),
        1 = erlang:trace(Caller, false, [send, 'receive']),
        Tracer ! {finish, Caller},
        receive
            {'DOWN', Monitor, process, Tracer, {trace_result, Safe}} ->
                {returned, {Value, Safe}};
            {'DOWN', Monitor, process, Tracer, Reason} ->
                error({tracer_failed, Reason})
        after 5000 ->
            error(tracer_timeout)
        end
    catch
        Class:Exception:Stack -> {raised, Class, Exception, Stack}
    end,
    1 = erlang:trace(Caller, false, [send, 'receive']),
    Cleanup = stop_tracer(Tracer, Monitor),
    case {Outcome, Cleanup} of
        {{returned, Result}, ok} -> Result;
        {{returned, _}, {error, Failure}} -> error(Failure);
        {{raised, OriginalClass, OriginalReason, OriginalStack}, _} ->
            case Cleanup of
                ok -> ok;
                {error, Failure} ->
                    %% A cleanup failure must not replace the original stack.
                    logger:error("Trace cleanup failed: ~p", [Failure])
            end,
            erlang:raise(OriginalClass, OriginalReason, OriginalStack)
    end.

stop_tracer(Tracer, Monitor) ->
    %% The result receive may already have consumed the original DOWN. A fresh
    %% monitor lets both paths confirm termination without waiting twice for it.
    Shutdown = monitor(process, Tracer),
    exit(Tracer, kill),
    try
        receive
            {'DOWN', Shutdown, process, Tracer, _} -> ok
        after 5000 ->
            {error, {tracer_cleanup_timeout, Tracer}}
        end
    after
        demonitor(Shutdown, [flush]),
        demonitor(Monitor, [flush])
    end.

trace_loop(Caller, OwnerMonitor, Delivery, Safe) ->
    receive
        {trace, Caller, send, Message, _} ->
            trace_loop(Caller, OwnerMonitor, Delivery,
                       Safe andalso not contains_payload(Message));
        {trace, Caller, 'receive', Message} ->
            trace_loop(Caller, OwnerMonitor, Delivery,
                       Safe andalso not contains_payload(Message));
        {finish, Caller} when Delivery =:= none ->
            %% Keep the delivery marker here, not in the shared test caller.
            %% Even a timeout/kill cannot leave a late marker in that caller.
            Reference = erlang:trace_delivered(Caller),
            trace_loop(Caller, OwnerMonitor, Reference, Safe);
        {trace_delivered, Caller, Delivery} when is_reference(Delivery) ->
            %% The monitor is the only reply channel: it also proves exit.
            exit({trace_result, Safe});
        {'DOWN', OwnerMonitor, process, Caller, _} ->
            ok
    end.

current_tracer() ->
    {tracer, Tracer} = erlang:trace_info(self(), tracer),
    true = is_pid(Tracer),
    Tracer.

trace_is_clean(Tracer) ->
    Caller = self(),
    {messages, Messages} = process_info(Caller, messages),
    {monitors, Monitors} = process_info(Caller, monitors),
    erlang:trace_info(Caller, flags) =:= {flags, []}
        andalso not is_process_alive(Tracer)
        andalso not lists:member({process, Tracer}, Monitors)
        andalso not lists:any(fun
            ({'DOWN', _, process, Process, _}) when Process =:= Tracer -> true;
            ({Process, _}) when Process =:= Tracer -> true;
            ({trace_delivered, Process, _}) when Process =:= Caller -> true;
            (_) -> false
        end, Messages).

check_assertion_exception(Callback) ->
    try Callback() of
        _ -> false
    catch
        error:#{gleam_error := assert} -> true
    end.

contains_payload({callback_value, _, _}) -> true;
contains_payload({?MODULE, original_callback, 0, _}) -> true;
contains_payload(Tuple) when is_tuple(Tuple) ->
    lists:any(fun contains_payload/1, tuple_to_list(Tuple));
contains_payload(List) when is_list(List) ->
    lists:any(fun contains_payload/1, List);
contains_payload(_) -> false.

raise_original() ->
    %% Known stack and an arbitrary reason exercise re-raise, not recreation.
    erlang:raise(error, {original_exception, [1, 2, 3]},
                 [{?MODULE, original_callback, 0, [{file, "original_callback.erl"}, {line, 42}]}]).

raise_cleanup() -> throw(different_cleanup_exception).

check_original_exception(Callback) ->
    try Callback() of
        _ -> false
    catch
        error:{original_exception, [1, 2, 3]}:Stack ->
            Stack =:= [{?MODULE, original_callback, 0,
                        [{file, "original_callback.erl"}, {line, 42}]}]
    end.
