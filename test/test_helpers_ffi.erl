-module(test_helpers_ffi).
-export([did_panic/1, identity/1, is_table_open/1,
         write_raw_objects/3, read_raw_objects/1,
         with_dets_info_trace/1, aggregate_info_checks/1]).

%% Shared by sequential raw-fixture readers and writers; never derive atoms
%% from paths. Call only while the fixture is closed by the public API.
-define(RAW_OBJECTS_TABLE, slate_test_raw_objects).

%% Gleam test constructors Set/Bag/DuplicateBag are these zero-arity atoms.
%% Objects are caller-supplied tuples, including intentionally malformed pairs.
write_raw_objects(Path, Type, Objects)
        when Type =:= set; Type =:= bag; Type =:= duplicate_bag ->
    with_raw_objects(Path, [{type, Type}], fun(Name) ->
        try dets:insert(Name, Objects) of
            ok -> {ok, nil};
            {error, _} = Error -> Error
        catch
            error:badarg -> {error, badarg}
        end
    end).

read_raw_objects(Path) ->
    with_raw_objects(Path, [{access, read}], fun(Name) ->
        case dets:foldl(fun(Object, Acc) -> [Object | Acc] end, [], Name) of
            {error, _} = Error -> Error;
            Objects -> {ok, Objects}
        end
    end).

with_raw_objects(Path, Options, Work) ->
    Filename = unicode:characters_to_list(Path),
    case dets:open_file(?RAW_OBJECTS_TABLE, [{file, Filename} | Options]) of
        {ok, Name} ->
            try
                try Work(Name)
                after
                    %% Close even if Work raises, and expose close errors as
                    %% Results rather than discarding them in the after clause.
                    case dets:close(Name) of
                        ok -> ok;
                        {error, Reason} ->
                            throw({raw_objects_close_error, Reason})
                    end
                end
            catch
                throw:{raw_objects_close_error, CloseReason} ->
                    {error, CloseReason}
            end;
        {error, _} = Error -> Error
    end.

%% Unsafe identity function used by test_helper.unsafe_decoder/0
%% to bypass type checking in tests with complex value types.
identity(X) -> X.

did_panic(Callback) ->
    try
        _ = Callback(),
        false
    catch
        _:_ -> true
    end.

is_table_open(Path) ->
    CanonicalPath = slate_dets_ffi:canonicalize_path(Path),
    lists:any(
        fun(Name) ->
            case dets:info(Name, filename) of
                undefined -> false;
                OpenPath -> slate_dets_ffi:canonicalize_path(OpenPath) =:= CanonicalPath
            end
        end,
        dets:all()
    ).

%% Returns {callback value, dets:info/1 calls, actual DETS request sends}.
%% Keep the callback in its caller (DETS ownership is process-sensitive).
%% OTP 27+ sessions do not replace any existing tracer or global patterns.
with_dets_info_trace(Callback) ->
    {module, dets} = code:ensure_loaded(dets),
    Caller = self(),
    {Tracer, Monitor} = spawn_monitor(fun() ->
        OwnerMonitor = monitor(process, Caller),
        info_trace_loop(Caller, OwnerMonitor, none, 0, 0)
    end),
    try
        Session = trace:session_create(?MODULE, Tracer, []),
        try
            1 = trace:function(Session, {dets, info, 1}, true, []),
            1 = trace:process(Session, Caller, true, [call, send]),
            Value = Callback(),
            1 = trace:process(Session, Caller, false, [call, send]),
            Tracer ! {finish, Caller, Session},
            receive
                {'DOWN', Monitor, process, Tracer, {info_trace_result, Calls, Requests}} ->
                    {Value, Calls, Requests};
                {'DOWN', Monitor, process, Tracer, Reason} ->
                    error({info_tracer_failed, Reason})
            after 5000 ->
                error(info_trace_timeout)
            end
        after
            trace:session_destroy(Session)
        end
    after
        %% Also clean up when the callback asserts, throws, or exits.
        CleanupMonitor = monitor(process, Tracer),
        exit(Tracer, kill),
        receive {'DOWN', CleanupMonitor, process, Tracer, _} -> ok
        after 5000 -> error(info_tracer_cleanup_timeout)
        end,
        demonitor(Monitor, [flush])
    end.

info_trace_loop(Caller, OwnerMonitor, Delivery, Calls, Requests) ->
    receive
        {trace, Caller, call, {dets, info, [_Name]}} ->
            info_trace_loop(Caller, OwnerMonitor, Delivery, Calls + 1, Requests);
        {trace, Caller, send, {'$dets_call', {Caller, Ref}, _Operation}, _To}
                when is_reference(Ref) ->
            info_trace_loop(Caller, OwnerMonitor, Delivery, Calls, Requests + 1);
        {trace, Caller, send, _Message, _To} ->
            info_trace_loop(Caller, OwnerMonitor, Delivery, Calls, Requests);
        {finish, Caller, Session} ->
            Ref = trace:delivered(Session, Caller),
            info_trace_loop(Caller, OwnerMonitor, Ref, Calls, Requests);
        {trace_delivered, Caller, Delivery} when is_reference(Delivery) ->
            exit({info_trace_result, Calls, Requests});
        {'DOWN', OwnerMonitor, process, Caller, _} ->
            ok
    end.

%% A Gleam test can bind this as fn(String) -> Nil. The supplied path must
%% be a closed, disposable fixture; test on a Unicode path as well as ASCII.
%% Check pending writes (no sync), all table types, read-only and both handle
%% representations. Expected data reads occur outside the trace scope.
aggregate_info_checks(Path) ->
    try
        lists:foreach(fun({Type, Count}) ->
            nil = with_raw_objects(Path, [{type, Type}, {auto_save, infinity}],
                fun(Name) ->
                    ok = dets:insert(Name, [{key, 1}, {key, 2}, {key, 2}]),
                    check_aggregate_info(Name, Count)
                end),
            nil = with_raw_objects(Path, [{type, Type}, {access, read}, {auto_save, infinity}],
                fun(Name) -> check_aggregate_info(Name, Count) end),
            {ok, _} = file:read_file_info(Path),
            lists:foreach(fun(Reference) ->
                {{error, table_does_not_exist}, 1, 0} =
                    with_dets_info_trace(fun() -> slate_dets_ffi:info(Reference) end)
            end, [?RAW_OBJECTS_TABLE, {slate_exclusive, ?RAW_OBJECTS_TABLE}]),
            ok = file:delete(Path)
        end, [{set, 1}, {bag, 2}, {duplicate_bag, 3}]),
        nil
    after
        case file:delete(Path) of
            ok -> ok;
            {error, enoent} -> ok;
            {error, Reason} -> error({aggregate_info_cleanup_failed, Reason})
        end
    end.

check_aggregate_info(Name, Count) ->
    lists:foreach(fun(Reference) ->
        {{ok, {table_info, FileSize, Count, FilePath}}, 1, 1} =
            with_dets_info_trace(fun() -> slate_dets_ffi:info(Reference) end),
        true = is_integer(FileSize) andalso FileSize > 0,
        FileSize = dets:info(Name, file_size),
        FilePath = unicode:characters_to_binary(dets:info(Name, filename))
    end, [Name, {slate_exclusive, Name}]),
    nil.
