-module(exclusive_inspection_test_ffi).
-export([with_fixture/2, prepare/2, disappearing_open/1, raw_filenames_supported/0,
         deleted_parent_supported/0]).

deleted_parent_supported() ->
    case os:type() of
        {unix, _} -> true;
        Platform ->
            %% Windows deletion remains pending until the open DETS handle
            %% closes, so its parent cannot be removed while the writer lives.
            logger:warning(#{event => slate_test_fixture_unsupported,
                             fixture => deleted_parent, platform => Platform}),
            false
    end.

raw_filenames_supported() ->
    %% APFS rejects invalid UTF-8 filenames even under +fnl. Exercise the
    %% genuine raw-byte case on Linux rather than fabricating DETS metadata.
    os:type() =:= {unix, linux} andalso file:native_name_encoding() =:= latin1.

%% Real DETS filenames, including raw bytes that cannot be represented by a
%% Gleam String. All resources belong to this process; tests run sequentially.
with_fixture(Mode, Callback) ->
    Root = filename:absname("test_exclusive_inspect_" ++
                           integer_to_list(erlang:unique_integer([positive]))),
    Path = unicode:characters_to_binary(filename:join(Root, "target.dets")),
    ok = file:make_dir(Root),
    try
        Cleanup = prepare(Path, Mode),
        try Callback(Path, exclusive_inspection_table)
        after Cleanup() end
    after
        delete(Path),
        delete(<<Path/binary, ".slate.lock">>),
        ok = file:del_dir(Root)
    end.

prepare(Path, Mode) ->
    %% Seed an actual target, including for same-file alias/move fixtures.
    {ok, exclusive_inspection_seed} =
        dets:open_file(exclusive_inspection_seed, [{file, binary_to_list(Path)}]),
    ok = dets:close(exclusive_inspection_seed),
    Parent = filename:dirname(Path),
    Directory = <<Path/binary, ".directory">>,
    Filename = case Mode of
        plain -> <<Parent/binary, "/unrelated.dets">>;
        deleted_parent ->
            ok = file:make_dir(Directory),
            <<Directory/binary, "/unrelated.dets">>;
        _ -> <<Parent/binary, "/unrelated-", 255, ".dets">>
    end,
    case Mode of
        raw_alias -> ok = file:make_symlink(Path, Filename);
        _ -> ok
    end,
    try
        {ok, exclusive_inspection_table} =
            dets:open_file(exclusive_inspection_table, [{file, binary_to_list(Filename)}]),
        try
            case Mode of
                deleted_parent ->
                    ok = file:delete(Filename),
                    ok = file:del_dir(Directory);
                raw_deleted -> ok = file:delete(Filename);
                Moved when Moved =:= raw_moved; Moved =:= raw_moved_recreated ->
                    %% The undecodable original name no longer exists, but
                    %% this writer now has exactly the target's identity.
                    ok = file:delete(Path),
                    ok = file:rename(Filename, Path),
                    case Moved of
                        raw_moved_recreated ->
                            %% The recorded name now has a different inode,
                            %% but the original DETS fd still writes Path.
                            ok = file:write_file(Filename, <<"replacement">>);
                        raw_moved -> ok
                    end;
                _ -> ok
            end,
            fun() ->
                try ok = dets:close(exclusive_inspection_table)
                after delete(Filename), delete_directory(Directory) end
            end
        catch Class:Reason:Stack ->
            dets:close(exclusive_inspection_table),
            erlang:raise(Class, Reason, Stack)
        end
    catch Class2:Reason2:Stack2 ->
        delete(Filename),
        delete_directory(Directory),
        erlang:raise(Class2, Reason2, Stack2)
    end.

%% The actual server is confirmed dead before its real handle is returned.
%% There is deliberately no fabricated PID or mocked inspection result.
disappearing_open(Path) ->
    {ok, Table} = slate_dets_ffi:open_exclusive_set(Path, no_repair, read_write),
    Pid = dets:info(slate_dets_ffi:table_name(Table), pid),
    Monitor = monitor(process, Pid),
    {ok, nil} = slate_dets_ffi:close(Table),
    receive {'DOWN', Monitor, process, Pid, _} -> {ok, Table}
    after 5000 -> error(disappearing_table_did_not_stop)
    end.

delete(Path) ->
    case file:delete(Path) of
        ok -> ok;
        {error, enoent} -> ok;
        Error -> error({inspection_fixture_cleanup, Path, Error})
    end.

delete_directory(Path) ->
    case file:del_dir(Path) of
        ok -> ok;
        {error, enoent} -> ok;
        Error -> error({inspection_fixture_cleanup, Path, Error})
    end.
