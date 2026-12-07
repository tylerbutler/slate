-module(unicode_filename_test_ffi).
-export([translation_cases/0, rename_cases/0, exclusive_input_errors/0, encoded_error_cases/0,
         identity_checks/0, with_foreign_filename/2, registry_failure/0,
         registry_failure_fixture/1, run/0]).

%% Dependency-free, sequential check for environments without Gleam. The
%% Gleam tests remain necessary to check the declared external return types.
run() ->
    true = identity_checks(),
    Cases = translation_cases() ++ encoded_error_cases(),
    lists:foreach(fun check_diagnostic/1, Cases),
    lists:foreach(fun({{access_denied, {file_error_context, none, Detail}}, Detail}) ->
        true = is_list(unicode:characters_to_list(Detail))
    end, rename_cases()),
    lists:foreach(fun({{unexpected_error, Detail}, Raw}) ->
        true = binary:match(Detail, Raw) =/= nomatch,
        true = is_list(unicode:characters_to_list(Detail))
    end, exclusive_input_errors()),
    lists:foreach(fun(Kind) ->
        with_foreign_filename(Kind, fun(Path, Fence) ->
            {ok, Table} = slate_dets_ffi:open_set(Path, no_repair),
            {ok, nil} = slate_dets_ffi:insert(Table, {key, 42}),
            {ok, nil} = slate_dets_ffi:close(Table),
            close_lifetime_test_ffi:await_released(Path),
            nil = Fence(),
            {ok, Next} = slate_dets_ffi:open_set(Path, no_repair),
            {ok, {key, 42}} = slate_dets_ffi:lookup(Next, key),
            {ok, nil} = slate_dets_ffi:close(Next),
            close_lifetime_test_ffi:await_released(Path)
        end)
    end, [invalid_binary, incomplete_binary, invalid_codepoint]),
    Valid = <<"private/é_資料.dets"/utf8>>,
    lists:foreach(fun({{Kind, {file_error_context, {some, Filename}, Detail}}, Code, Detail}) ->
        Valid = Filename,
        Code = atom_to_binary(Kind)
    end, file_error_test_ffi:file_errors(Valid)),
    {access_denied, {file_error_context, none,
        <<"{file_error,{\"café.dets\",\"résumé.dets\"},eacces}"/utf8>>}} =
        file_error_test_ffi:unicode_rename_error(),
    io:format("unicode filename regressions passed (~p diagnostic cases)~n",
              [length(Cases) + 10]),
    nil.

check_diagnostic({{unexpected_error, Detail}, Raw, Reason}) ->
    true = is_binary(Detail),
    true = binary:match(Detail, Raw) =/= nomatch,
    true = binary:match(Detail, Reason) =/= nomatch,
    true = is_list(unicode:characters_to_list(Detail)).

translation_cases() ->
    [begin
         Error = {file_error, Path, {error, {error, enoent}}},
         {slate_dets_ffi:translate_error({error, Error}), detail(Path),
          <<"{error,{error,enoent}}">>}
     end || Path <- invalid_paths()] ++
    [{slate_dets_ffi:translate_error({Kind, Path}), detail(Path), detail(Kind)}
     || Path <- invalid_paths(),
        Kind <- [access_mode, type_mismatch, keypos_mismatch,
                 incompatible_arguments, no_more_space_on_file,
                 not_a_dets_file, needs_repair]] ++
    [{slate_dets_ffi:translate_error({file_error, foreign_filename, eacces}),
      <<"foreign_filename">>, <<"eacces">>}].

rename_cases() ->
    [begin
         Error = {file_error, {Path, <<"destination.dets">>}, {error, eacces}},
         {slate_dets_ffi:translate_error({error, Error}), detail(Error)}
     end || Path <- invalid_paths()].

exclusive_input_errors() ->
    [begin
         {error, Error} = slate_dets_ffi:open_exclusive_set(Path, no_repair, read_write),
         {Error, detail(Path)}
     end || Path <- invalid_paths()].

encoded_error_cases() ->
    lists:append([with_foreign_filename(Kind, fun(_Path, _Fence) ->
        %% Exercise translation from the actual exclusive operation catch/
        %% result paths, not only the exported translate_error/1 classifier.
        Name = get({?MODULE, name}),
        Raw = detail(dets:info(Name, filename)),
        [begin
             {error, Error} = slate_dets_ffi:delete_all(Reference),
             {Error, Raw, <<"access_mode">>}
         end || Reference <- [Name, {slate_exclusive, Name}]] ++
        [begin
             {error, Error} = slate_dets_ffi:info_path(Reference),
             {Error, Raw, <<"filename_encoding">>}
         end || Reference <- [Name, {slate_exclusive, Name}]]
    end) || Kind <- [invalid_binary, incomplete_binary, invalid_codepoint]]).

invalid_paths() -> [<<255>>, <<195>>, [16#110000], [16#D800], [-1]].

identity_checks() ->
    Raw = <<"/foreign/./unused/../", 255>>,
    Incomplete = <<"/foreign/./unused/../", 195>>,
    %% A root-relative Unix spelling acquires the current drive on Windows.
    %% Keep the malformed components binary throughout the expected identity.
    Root = filename:absname(<<"/">>),
    ExpectedRaw = filename:join([Root, <<"foreign">>, <<255>>]),
    ExpectedIncomplete = filename:join([Root, <<"foreign">>, <<195>>]),
    Valid = <<"café.dets"/utf8>>,
    slate_dets_ffi:canonicalize_open_path(Raw) =:= ExpectedRaw
        andalso slate_dets_ffi:canonicalize_open_path(Incomplete) =:= ExpectedIncomplete
        andalso slate_dets_ffi:canonicalize_open_path(Valid) =:=
            slate_dets_ffi:canonicalize_path(unicode:characters_to_list(Valid))
        andalso slate_dets_ffi:canonicalize_open_path([16#110000]) =:=
            {invalid_filename, [16#110000], {error, [], [16#110000]}}.

%% OTP 29 and macOS reject invalid binary filenames at open. Change only a
%% real raw table's reported filename under the OTP system barrier, so the
%% regression still reaches scans, slot allocation, and real non-owner fences.
%% Find the field by its old value, not a version-specific record offset.
%% Restore it before owner close; no file operation uses the changed filename.
with_foreign_filename(Kind, Callback) ->
    Prefix = "test_unicode_filename_" ++
        integer_to_list(erlang:unique_integer([positive, monotonic])),
    Path = list_to_binary(Prefix ++ ".dets"),
    Canonical = slate_dets_ffi:canonicalize_path(Path),
    Index = erlang:phash2(Canonical, 4096),
    Name = list_to_atom("slate_dets_" ++ integer_to_list(Index)),
    Filename = Prefix ++ ".foreign.dets",
    undefined = dets:info(Name, owner),
    {ok, Name} = dets:open_file(Name, [{file, Filename}, {auto_save, infinity}]),
    ok = dets:close(Name),
    {ok, Name} = dets:open_file(Name, [{file, Filename}, {access, read},
                                    {auto_save, infinity}]),
    Pid = dets:info(Name, owner),
    Original = dets:info(Name, filename),
    Foreign = case Kind of
        invalid_binary -> <<"/foreign/", 255>>;
        incomplete_binary -> <<"/foreign/", 195>>;
        invalid_codepoint -> [$/, 16#110000]
    end,
    Previous = put({?MODULE, name}, Name),
    Outcome = capture(fun() ->
        replace_filename(Pid, Original, Foreign),
        Foreign = dets:info(Name, filename),
        Fence = fun() ->
            %% Mismatch must release only this reservation, not kill the
            %% service. Same raw-byte identity must retain the live writer.
            {ok, Token, Name, []} = slate_dets_lifetime:begin_open(Canonical, Name),
            Registry = whereis(slate_dets_lifetime),
            ok = slate_dets_lifetime:failed(Token),
            true = is_process_alive(Registry),
            error = slate_dets_lifetime:find(Canonical),
            case is_binary(Foreign) of
                true ->
                    RawIdentity = slate_dets_ffi:canonicalize_open_path(Foreign),
                    {ok, RawToken, Name, []} =
                        slate_dets_lifetime:begin_open(RawIdentity, Name),
                    ok = slate_dets_lifetime:failed(RawToken),
                    {ok, Name} = slate_dets_lifetime:find(RawIdentity),
                    {monitors, Monitors} = process_info(Registry, monitors),
                    true = lists:member({process, Pid}, Monitors);
                false -> ok % Invalid code points have no raw-byte identity.
            end,
            nil
        end,
        Callback(Path, Fence)
    end),
    %% Every stage runs even if restoration or the registry fails. Capture
    %% exceptions only to defer re-raising: the callback's original class,
    %% reason and stack win; on success the first cleanup failure is raised.
    Cleanup = lists:map(fun capture/1, [
        fun() ->
            case Previous of
                undefined -> erase({?MODULE, name});
                _ -> put({?MODULE, name}, Previous)
            end
        end,
        fun() -> replace_filename(Pid, Foreign, Original) end,
        fun() ->
            %% Close any caller-owned unrelated table on assertion failure too.
            case slate_dets_lifetime:find(Canonical) of
                {ok, Unrelated} -> {ok, nil} = slate_dets_ffi:close(Unrelated);
                error -> ok
            end
        end,
        fun() -> ok = dets:close(Name) end,
        fun() -> await_down(Pid) end,
        fun() -> close_lifetime_test_ffi:await_released(Path) end,
        fun() ->
            RawPath = slate_dets_ffi:canonicalize_open_path(Foreign),
            await_release(RawPath, erlang:monotonic_time(millisecond) + 5000)
        end,
        fun() -> delete_fixture_file(Filename) end,
        fun() -> delete_fixture_file(Path) end
    ]),
    finish(Outcome, Cleanup).

capture(Action) ->
    try {returned, Action()}
    catch Class:Reason:Stack -> {raised, Class, Reason, Stack}
    end.

finish({raised, Class, Reason, Stack}, _) ->
    erlang:raise(Class, Reason, Stack);
finish({returned, Value}, []) -> Value;
finish({returned, _}, [{raised, Class, Reason, Stack} | _]) ->
    erlang:raise(Class, Reason, Stack);
finish(Outcome, [{returned, _} | Rest]) -> finish(Outcome, Rest).

delete_fixture_file(Path) ->
    case file:delete(Path) of
        ok -> ok;
        {error, enoent} -> ok;
        {error, Reason} -> error({unicode_fixture_delete_failed, Path, Reason})
    end.

registry_failure() ->
    %% Like close_lifetime's registry failure fixture, kill the service only
    %% in disposable VMs. Use the running OTP executable, not PATH or a shim.
    lists:foreach(fun(Mode) ->
        Eval = lists:flatten(io_lib:format(
            "unicode_filename_test_ffi:registry_failure_fixture(~p), halt().", [Mode])),
        Args = ["+S", "2", "+A", "1", "-noshell", "-pa"] ++ code:get_path() ++
            ["-eval", Eval],
        Port = open_port({spawn_executable, exclusive_vm_test_ffi:erl_executable()},
                         [binary, exit_status, stderr_to_stdout, {args, Args}]),
        try await_vm(Port, <<>>)
        after
            try port_close(Port) catch error:badarg -> ok end
        end
    end, [failure, success]),
    nil.

await_vm(Port, Output) ->
    receive
        {Port, {data, Data}} -> await_vm(Port, <<Output/binary, Data/binary>>);
        {Port, {exit_status, 0}} ->
            true = binary:match(Output, <<"unicode_registry_cleanup_ok">>) =/= nomatch,
            nil;
        {Port, {exit_status, Code}} ->
            error({unicode_registry_fixture_failed, Code, Output})
    after 15000 -> error(unicode_registry_fixture_timeout)
    end.

registry_failure_fixture(Mode) ->
    spawn(fun() -> timer:sleep(10000), erlang:halt(99) end),
    OriginalFailure = {unicode_callback_failed, make_ref()},
    Sentinel = make_ref(),
    put({?MODULE, name}, Sentinel),
    Outcome = capture(fun() ->
        with_foreign_filename(invalid_binary, fun(Path, Fence) ->
            nil = Fence(),
            Name = get({?MODULE, name}),
            Pid = dets:info(Name, owner),
            Filename = <<(filename:rootname(Path))/binary, ".foreign.dets">>,
            Registry = whereis(slate_dets_lifetime),
            put({?MODULE, owned}, {Name, Pid, Path, Filename, Registry}),
            Ref = monitor(process, Registry),
            exit(Registry, kill),
            receive {'DOWN', Ref, process, Registry, killed} -> ok
            after 5000 -> error(unicode_registry_not_killed)
            end,
            case Mode of
                success -> nil;
                failure ->
                    try error(OriginalFailure)
                    catch error:OriginalFailure:Stack ->
                        put({?MODULE, original_stack}, Stack),
                        erlang:raise(error, OriginalFailure, Stack)
                    end
            end
        end)
    end),
    case Mode of
        failure ->
            {raised, error, OriginalFailure, OriginalStack} = Outcome,
            OriginalStack = get({?MODULE, original_stack});
        success ->
            {raised, error, {slate_dets_lifetime_unavailable, _}, _} = Outcome
    end,
    Sentinel = get({?MODULE, name}),
    {Name, Pid, Path, Filename, Registry} = get({?MODULE, owned}),
    false = is_process_alive(Pid),
    undefined = dets:info(Name, owner),
    {error, enoent} = file:read_file(Filename),
    {error, enoent} = file:read_file(Path),
    undefined = whereis(slate_dets_lifetime),
    Registry = persistent_term:get(slate_dets_lifetime),
    io:format("unicode_registry_cleanup_ok (~p)~n", [Mode]),
    nil.

replace_filename(Pid, Old, New) ->
    _ = sys:replace_state(Pid, fun(State) ->
        Fields = tuple_to_list(State),
        [_] = [Field || Field <- Fields, Field =:= Old],
        list_to_tuple([case Field of Old -> New; _ -> Field end || Field <- Fields])
    end),
    ok.

await_down(Pid) ->
    Ref = monitor(process, Pid),
    try
        receive {'DOWN', Ref, process, Pid, _} -> ok
        after 5000 -> error(unicode_fixture_table_still_alive)
        end
    after demonitor(Ref, [flush])
    end.

await_release(Path, Deadline) ->
    case slate_dets_lifetime:find(Path) of
        error -> ok;
        {ok, _} ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> timer:sleep(1), await_release(Path, Deadline);
                false -> error(unicode_fixture_reservation_not_released)
            end
    end.

detail(Term) -> unicode:characters_to_binary(io_lib:format("~p", [Term])).
