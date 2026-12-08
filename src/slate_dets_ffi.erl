-module(slate_dets_ffi).
-include_lib("kernel/include/file.hrl").
-export([
    open_set/2, open_bag/2, open_duplicate_bag/2,
    open_set_with_access/3, open_bag_with_access/3, open_duplicate_bag_with_access/3,
    open_exclusive_set/3, open_exclusive_bag/3, open_exclusive_duplicate_bag/3,
    close/1, insert/2, insert_new/2, insert_new_object/2,
    lookup/2, lookup_all/2, decode_pair/1, delete_key/2, delete_object/2, delete_all/1,
    member/2, sync/1, fold/3, to_list/1,
    info/1, info_size/1, info_file_size/1, info_path/1, table_name/1,
    is_dets_file/1, update_counter/3,
    canonicalize_path/1, canonicalize_open_path/1,
    file_identity/1, same_file/2, translate_error/1
]).

-define(TABLE_NAME_POOL_SIZE, 4096).

%% Primitive decoder boundary: the error payload is the typed placeholder
%% required by gleam/dynamic/decode.new_primitive_decoder, not decoded data.
decode_pair({Key, Value}) -> {ok, {Key, Value}};
decode_pair(_) -> {error, {nil, nil}}.

%% ── Open ────────────────────────────────────────────────────────────────

open_set(Path, Repair) ->
    do_open(Path, set, Repair, read_write).

open_bag(Path, Repair) ->
    do_open(Path, bag, Repair, read_write).

open_duplicate_bag(Path, Repair) ->
    do_open(Path, duplicate_bag, Repair, read_write).

open_set_with_access(Path, Repair, Access) ->
    do_open(Path, set, Repair, Access).

open_bag_with_access(Path, Repair, Access) ->
    do_open(Path, bag, Repair, Access).

open_duplicate_bag_with_access(Path, Repair, Access) ->
    do_open(Path, duplicate_bag, Repair, Access).

open_exclusive_set(Path, Repair, Access) ->
    exclusive_open(Path, set, Repair, Access).

open_exclusive_bag(Path, Repair, Access) ->
    exclusive_open(Path, bag, Repair, Access).

open_exclusive_duplicate_bag(Path, Repair, Access) ->
    exclusive_open(Path, duplicate_bag, Repair, Access).

exclusive_open(Path, Type, Repair, Access) ->
    DetsPath = case os:type() of
        {win32, _} -> windows_dets_path(Path);
        {unix, _} -> Path
    end,
    case filename_to_list(DetsPath) of
        {ok, Filename} -> do_open(Filename, Type, Repair, Access, true);
        {error, Encoding} ->
            {error, unexpected_error({filename_encoding, Path, Encoding})}
    end.

%% Rust canonicalization uses extended drive paths; OTP filename normalization
%% treats their prefix as a component and can turn them into drive-relative paths.
windows_dets_path(<<"\\\\?\\", Rest/binary>>) -> Rest;
windows_dets_path(Path) -> Path.

do_open(Path, Type, Repair, Access) ->
    do_open(Path, Type, Repair, Access, false).

do_open(Path, Type, Repair, Access, Unicode) ->
    try
        RepairValue = repair_value(Repair),
        AccessValue = access_value(Access),
        %% Missing aliases have no inode yet, and repair can replace an inode.
        %% Serialize admission, including identity discovery and publication.
        %% Work still runs in the caller: DETS ownership must not move.
        case coordinated(open_admission, fun() ->
            ok = slate_dets_lifetime:await_idle(),
            CanonicalPath = canonicalize_path(Path),
            GatePath = open_gate_path(CanonicalPath),
            Options = [{file, CanonicalPath}, {type, Type},
                       {repair, RepairValue}, {access, AccessValue}],
            coordinated({open, GatePath}, fun() ->
                open_table(CanonicalPath, Options, 0)
            end)
        end) of
            {ok, Name} ->
                Reference = case Unicode of true -> {slate_exclusive, Name}; false -> Name end,
                {ok, Reference};
            {error, OpenReason} -> {error, translate_open_error(Unicode, OpenReason)}
        end
    catch
        _:CatchReason -> {error, translate_open_error(Unicode, CatchReason)}
    end.

open_gate_path(CanonicalPath) ->
    case slate_dets_lifetime:find(CanonicalPath) of
        {ok, Existing} ->
            case slate_dets_lifetime:path(Existing) of
                {ok, ReservedPath} -> ReservedPath;
                %% Final close can prune after discovery, before path lookup.
                %% Re-discover under admission; no new opener can race us.
                error -> open_gate_path(CanonicalPath)
            end;
        error -> CanonicalPath
    end.

%% Opening has no existing table handle: badarg is an invalid open argument,
%% not evidence that a previously opened table has disappeared.
translate_open_error(_Unicode, badarg) -> unexpected_error(badarg);
translate_open_error(Unicode, {error, Reason}) -> translate_open_error(Unicode, Reason);
translate_open_error(Unicode, Reason) -> translate_encoded_error(Unicode, Reason).

open_table(_CanonicalPath, _Options, Attempts) when Attempts >= ?TABLE_NAME_POOL_SIZE ->
    erlang:error(no_available_table_name);
open_table(CanonicalPath, Options, Attempts) ->
    Candidate = table_name_for_path(CanonicalPath),
    %% Raw DETS tables can use a different spelling of the same inode.
    %% Shared dets:open_file requires the original filename in its options.
    SelectedPath = case dets:info(Candidate, filename) of
        undefined -> CanonicalPath;
        Filename ->
            case canonicalize_open_path(Filename) of
                {invalid_filename, _, _} -> CanonicalPath;
                OpenPath ->
                    case same_file(OpenPath, CanonicalPath) of
                        true -> OpenPath;
                        false -> CanonicalPath
                    end
            end
    end,
    %% Reserve before starting DETS, so caller death cannot lose the selected
    %% name while a DETS open/automatic close is still in flight.
    case slate_dets_lifetime:begin_open(SelectedPath, Candidate) of
        busy -> open_table(CanonicalPath, Options, Attempts + 1);
        {ok, Token, Name, Pids} ->
            Prepared = try reserved_options(CanonicalPath, Options, Name, Pids)
            catch
                Class:Reason:Stack ->
                    ok = slate_dets_lifetime:failed(Token),
                    erlang:raise(Class, Reason, Stack)
            end,
            case Prepared of
                {ok, OpenOptions} ->
                    open_reserved(CanonicalPath, OpenOptions, Attempts, Token, Name);
                {error, PreparationReason} ->
                    ok = slate_dets_lifetime:failed(Token),
                    {error, PreparationReason}
            end
    end.

reserved_options(CanonicalPath, Options, Name, Pids) ->
    wait_if_closing(Name, Pids),
    {ok, ReservedPath} = slate_dets_lifetime:path(Name),
    %% An old hard link after repair is reserved, but no longer points at this
    %% writer's file. Do not attach it to the new inode or open another writer.
    case same_file(CanonicalPath, ReservedPath) of
        true ->
            %% DETS compares option filenames, not file identity. Raw clients
            %% may have opened a symlink/noncanonical spelling.
            OpenFilename = case dets:info(Name, filename) of
                undefined -> ReservedPath;
                ExistingFilename -> ExistingFilename
            end,
            {ok, lists:keyreplace(file, 1, Options, {file, OpenFilename})};
        false -> {error, {incompatible_arguments, CanonicalPath}}
    end.

wait_if_closing(_Name, []) -> ok;
wait_if_closing(Name, [Pid | Rest]) ->
    case dets:info(Name, owner) of
        Pid -> ok;
        _ ->
            %% The registered name vanished, not necessarily the writer.
            %% Keep this operation's reservation until the old PID is gone.
            Ref = monitor(process, Pid),
            try
                receive {'DOWN', Ref, process, Pid, _} -> ok end
            after
                demonitor(Ref, [flush])
            end
    end,
    wait_if_closing(Name, Rest).

open_reserved(CanonicalPath, Options, Attempts, Token, Name) ->
    OpenResult = try dets:open_file(Name, Options)
    catch
        Class:Reason:Stack ->
            ok = slate_dets_lifetime:failed(Token),
            erlang:raise(Class, Reason, Stack)
    end,
    case OpenResult of
        {ok, Name} ->
            try
                ok = slate_dets_lifetime:opened(Token, dets:info(Name, owner))
            catch
                PublishClass:PublishReason:PublishStack ->
                    %% Publication failure must not leave this caller owning
                    %% a successful DETS open for which it received no handle.
                    %% The failed registry still blocks every later admission.
                    _ = mutate(Name, fun() -> close_lifetime(Name) end),
                    erlang:raise(PublishClass, PublishReason, PublishStack)
            end,
            {ok, Name};
        {error, incompatible_arguments} ->
            ok = slate_dets_lifetime:failed(Token),
            %% Slate reserves this name, but an uncoordinated raw DETS opener
            %% can still win it. Only an occupied SAME path is AlreadyOpen.
            %% If the winner closed before info, retry as well. Re-scan for an
            %% existing same-path table on every retry so shared opens reuse it.
            %% The exclusive caller retains its file lock throughout this call.
            case dets:info(Name, filename) of
                undefined ->
                    open_table(CanonicalPath, Options, Attempts + 1);
                OpenPath ->
                    case canonicalize_open_path(OpenPath) of
                        {invalid_filename, _, _} ->
                            open_table(CanonicalPath, Options, Attempts + 1);
                        ExistingPath ->
                            case same_file(ExistingPath, CanonicalPath) of
                                true ->
                                    %% OTP omits the filename for conflicting options.
                                    {error, {incompatible_arguments, CanonicalPath}};
                                false ->
                                    open_table(CanonicalPath, Options, Attempts + 1)
                            end
                    end
            end;
        {error, OpenReason} ->
            ok = slate_dets_lifetime:failed(Token),
            {error, OpenReason}
    end.

%% Gleam RepairPolicy constructors map to these atoms:
%%   auto_repair -> true, force_repair -> force, no_repair -> false
repair_value(auto_repair) -> true;
repair_value(force_repair) -> force;
repair_value(no_repair) -> false.

%% Gleam AccessMode constructors:
%%   read_write -> read_write, read_only -> read
access_value(read_write) -> read_write;
access_value(read_only) -> read.

canonicalize_path(Path) when is_binary(Path) ->
    canonicalize_path(binary_to_list(Path));
canonicalize_path(Path) when is_list(Path) ->
    Absolute = filename:absname(Path),
    case os:type() of
        {unix, _} -> resolve_parts(filename:split(Absolute), "/", 0);
        {win32, _} -> normalize_path(Absolute)
    end.

%% Resolve links BEFORE reducing "..". No case folding: the filesystem, not
%% a string transform, decides whether case variants refer to the same file.
resolve_parts([], Resolved, _Links) -> Resolved;
resolve_parts(["/" | Rest], _Resolved, Links) -> resolve_parts(Rest, "/", Links);
resolve_parts(["." | Rest], Resolved, Links) -> resolve_parts(Rest, Resolved, Links);
resolve_parts([".." | Rest], Resolved, Links) ->
    resolve_parts(Rest, filename:dirname(Resolved), Links);
resolve_parts([Part | Rest], Resolved, Links) ->
    Next = filename:join(Resolved, Part),
    case file:read_link(Next) of
        {ok, _Target} when Links >= 40 -> error({file_error, Next, eloop});
        {ok, Target} ->
            Absolute = filename:absname(Target, Resolved),
            resolve_parts(filename:split(Absolute) ++ Rest, "/", Links + 1);
        {error, Reason} when Reason =:= einval; Reason =:= enoent ->
            resolve_parts(Rest, Next, Links);
        %% Invalid filename arguments (including NUL) retain DETS's bare
        %% badarg diagnostic for the open-specific classifier.
        {error, badarg} -> error(badarg);
        {error, Reason} -> error({file_error, Next, Reason})
    end.

%% Private Erlang contract: none means absent, or Windows (deliberately still
%% path-only). Never treat OTP's zero/unknown inode as a verified identity.
%% These observations are not an OS lock against raw clients/external mutation.
file_identity(Path) ->
    case os:type() of
        {win32, _} -> none;
        {unix, _} ->
            case file:read_file_info(Path) of
                {ok, #file_info{inode = Inode, major_device = Major, minor_device = Minor}}
                  when is_integer(Inode), Inode > 0,
                       is_integer(Major), Major >= 0,
                       is_integer(Minor), Minor >= 0 ->
                    {unix, Major, Minor, Inode};
                {ok, _} -> error({unverified_file_identity, Path});
                {error, enoent} -> none;
                {error, Reason} -> error({file_error, Path, Reason})
            end
    end.

same_file(Path, Path) -> true;
same_file(First, Second) ->
    case file_identity(First) of
        none -> false;
        Identity -> Identity =:= file_identity(Second)
    end.

%% Path-only fallback for Windows and foreign raw binary filenames.
%% Collapse "." and ".." segments so that
%% "./foo.dets" and "../cwd/foo.dets"
%% resolve to the same canonical path.  Does NOT follow symlinks (the file
%% may not exist yet).
normalize_path(AbsolutePath) ->
    Parts = filename:split(AbsolutePath),
    %% Keep the root outside the reducible stack. OTP splits Windows UNC
    %% paths as ["//", Server, Share | Rest]; the share is also an anchor.
    {Anchor, Rest} = case Parts of
        ["//", Server, Share | Tail] -> {["//", Server, Share], Tail};
        [<<"//">>, Server, Share | Tail] -> {[<<"//">>, Server, Share], Tail};
        [Root | Tail] -> {[Root], Tail}
    end,
    filename:join(Anchor ++ normalize_parts(Rest, [])).

normalize_parts([], Acc) -> lists:reverse(Acc);
normalize_parts(["." | Rest], Acc) -> normalize_parts(Rest, Acc);
normalize_parts([<<".">> | Rest], Acc) -> normalize_parts(Rest, Acc);
normalize_parts([".." | Rest], [_ | Acc]) -> normalize_parts(Rest, Acc);
normalize_parts([<<"..">> | Rest], [_ | Acc]) -> normalize_parts(Rest, Acc);
normalize_parts([".." | Rest], []) -> normalize_parts(Rest, []);
normalize_parts([<<"..">> | Rest], []) -> normalize_parts(Rest, []);
normalize_parts([Part | Rest], Acc) -> normalize_parts(Rest, [Part | Acc]).

table_name_for_path(CanonicalPath) ->
    case slate_dets_lifetime:find(CanonicalPath) of
        {ok, Name} -> Name;
        error ->
            case find_open_table_for_path(CanonicalPath) of
                {ok, Name} -> Name;
                error -> allocate_table_name(CanonicalPath)
            end
    end.

find_open_table_for_path(CanonicalPath) ->
    find_open_table_for_path(dets:all(), CanonicalPath).

find_open_table_for_path([], _CanonicalPath) ->
    error;
find_open_table_for_path([Name | Rest], CanonicalPath) ->
    case dets:info(Name, filename) of
        undefined ->
            find_open_table_for_path(Rest, CanonicalPath);
        OpenPath ->
            case canonicalize_open_path(OpenPath) of
                {invalid_filename, _, _} ->
                    find_open_table_for_path(Rest, CanonicalPath);
                ExistingPath ->
                    case same_file(ExistingPath, CanonicalPath) of
                        true -> {ok, Name};
                        false -> find_open_table_for_path(Rest, CanonicalPath)
                    end
            end
    end.

allocate_table_name(CanonicalPath) ->
    Start = erlang:phash2(CanonicalPath, ?TABLE_NAME_POOL_SIZE),
    allocate_table_name(CanonicalPath, Start, 0).

allocate_table_name(_CanonicalPath, _Start, Attempts) when Attempts >= ?TABLE_NAME_POOL_SIZE ->
    %% Caught by the try-catch in do_open/5; translate_error/1 maps this
    %% to table_name_pool_exhausted (TableNamePoolExhausted in Gleam).
    erlang:error(no_available_table_name);
allocate_table_name(CanonicalPath, Start, Attempts) ->
    Index = (Start + Attempts) rem ?TABLE_NAME_POOL_SIZE,
    Name = table_name_atom(Index),
    case slate_dets_lifetime:available(Name, CanonicalPath) of
        false -> allocate_table_name(CanonicalPath, Start, Attempts + 1);
        true ->
            case dets:info(Name, filename) of
                undefined ->
                    Name;
                OpenPath ->
                    case canonicalize_open_path(OpenPath) of
                        {invalid_filename, _, _} ->
                            allocate_table_name(CanonicalPath, Start, Attempts + 1);
                        ExistingPath ->
                            case same_file(ExistingPath, CanonicalPath) of
                                true -> Name;
                                false -> allocate_table_name(CanonicalPath, Start, Attempts + 1)
                            end
                    end
            end
    end.

%% Private Erlang identity boundary, also used by lifetime fences. Decode
%% valid Unicode, unlike the intentionally byte-list legacy open input.
%% Foreign binaries can be raw OS filenames: keep them binary so filename
%% operations do not re-encode bytes as code points. Invalid lists have no
%% Unicode filename identity; retain the input and conversion diagnostic.
%% The invalid_filename diagnostic is not a path: reject it before same_file.
canonicalize_open_path(Path) when is_binary(Path); is_list(Path) ->
    case filename_to_list(Path) of
        {ok, Filename} -> canonicalize_path(Filename);
        {error, _Encoding} when is_binary(Path) ->
            normalize_path(filename:absname(Path));
        {error, Encoding} -> {invalid_filename, Path, Encoding}
    end;
canonicalize_open_path(Path) ->
    {invalid_filename, Path, badarg}.

filename_to_list(Path) ->
    try unicode:characters_to_list(Path) of
        Filename when is_list(Filename) -> {ok, Filename};
        Encoding -> {error, Encoding}
    catch
        error:badarg -> {error, badarg}
    end.

table_name_atom(Index) ->
    %% Bounded atom creation: creates at most TABLE_NAME_POOL_SIZE atoms.
    list_to_atom("slate_dets_" ++ integer_to_list(Index)).

%% ── Close / Sync ───────────────────────────────────────────────────────

%% Node-local FIFO admission only, not an OS/file lock. Work stays in the
%% caller so DETS opener ownership is unchanged. Never nest the same resource,
%% and never run user callbacks under these gates.
coordinated(Resource, Work) ->
    slate_dets_coordination:with(Resource, Work).

mutate(Name, Work) ->
    try coordinated({mutation, table_name(Name)}, Work)
    catch
        error:{slate_dets_coordination_unavailable, _} = Reason ->
            {error, translate_table_error(Name, Reason)}
    end.

close(Name) ->
    close_coordinated(Name).

close_gate(Resource, Work) ->
    try coordinated(Resource, Work)
    catch
        %% Service loss permanently blocks new opens/writes, but must not
        %% strand existing DETS owners. Run cleanup in this caller, without
        %% restarting admission or releasing any lifetime reservation early.
        error:{slate_dets_coordination_unavailable, _} -> Work()
    end.

close_coordinated(Name) ->
    %% Always path -> mutation, never the reverse. The lifetime reservation
    %% outlives this caller if it dies while DETS continues flushing the file.
    Path = try slate_dets_lifetime:path(table_name(Name))
           catch error:{slate_dets_lifetime_unavailable, _} -> error
           end,
    Work = fun() ->
        close_gate({mutation, table_name(Name)}, fun() -> close_lifetime(Name) end)
    end,
    case Path of
        {ok, CanonicalPath} -> close_gate({open, CanonicalPath}, Work);
        %% A lost registry prevents ALL new opens, but must not prevent cleanup.
        error -> Work()
    end.

close_lifetime(Name) ->
    case dets:info(table_name(Name), owner) of
        undefined -> close_unlocked(Name);
        Pid ->
            Ref = monitor(process, Pid),
            try
                Result = close_unlocked(Name),
                case dets:info(table_name(Name), owner) of
                    Pid -> Result; % Another opener still owns this table.
                    _ ->
                        receive {'DOWN', Ref, process, Pid, _} -> Result end
                end
            after
                demonitor(Ref, [flush])
            end
    end.

close_unlocked(Name) ->
    try dets:close(table_name(Name)) of
        ok -> {ok, nil};
        {error, Reason} -> {error, translate_table_error(Name, Reason)}
    catch
        _:Reason -> {error, translate_table_error(Name, Reason)}
    end.

sync(Name) ->
    try dets:sync(table_name(Name)) of
        ok -> {ok, nil};
        {error, Reason} -> {error, translate_table_error(Name, Reason)}
    catch
        _:Reason -> {error, translate_table_error(Name, Reason)}
    end.

%% ── Insert ──────────────────────────────────────────────────────────────

insert(Name, Objects) ->
    mutate(Name, fun() -> insert_unlocked(Name, Objects) end).

insert_unlocked(Name, Objects) ->
    try dets:insert(table_name(Name), Objects) of
        ok -> {ok, nil};
        {error, Reason} -> {error, translate_table_error(Name, Reason)}
    catch
        _:Reason -> {error, translate_table_error(Name, Reason)}
    end.

insert_new(Name, Objects) ->
    mutate(Name, fun() -> insert_new_unlocked(Name, Objects) end).

insert_new_unlocked(Name, Objects) ->
    try dets:insert_new(table_name(Name), Objects) of
        true -> {ok, nil};
        false -> {error, key_already_present};
        {error, Reason} -> {error, translate_table_error(Name, Reason)}
    catch
        _:Reason -> {error, translate_table_error(Name, Reason)}
    end.

%% For bag tables: rejects duplicate key-value pairs but allows same key
%% with different values. Looks up the literal tuple key, then checks exact
%% whole-object equality so '_' and '$N' atoms remain literal data.
%%
%% NOTE: This is NOT atomic. Between the lookup check and the insert,
%% another process could insert the same object. In practice the window is
%% tiny and the consequence is benign: both callers succeed, but DETS's own
%% bag deduplication ensures only one copy ends up in the table.
%% We cannot use dets:insert_new/2 here because it checks by KEY only,
%% whereas bag insert_new needs to check the exact KEY+VALUE pair.
%% Keep that documented check/insert race, but route the write through the
%% mutation gate. Do not acquire that gate around this call to insert/2.
insert_new_object(Name, Object) ->
    try dets:lookup(table_name(Name), element(1, Object)) of
        Objects when is_list(Objects) ->
            case lists:member(Object, Objects) of
                true -> {error, key_already_present};
                false -> insert(Name, Object)
            end;
        {error, Reason} ->
            {error, translate_table_error(Name, Reason)}
    catch
        _:Reason -> {error, translate_table_error(Name, Reason)}
    end.

%% ── Lookup ──────────────────────────────────────────────────────────────

%% For set tables: returns the whole object for Gleam decoding or not_found.
lookup(Name, Key) ->
    try dets:lookup(table_name(Name), Key) of
        [] -> {error, not_found};
        [Object | _] -> {ok, Object};
        {error, Reason} -> {error, translate_table_error(Name, Reason)}
    catch
        _:Reason -> {error, translate_table_error(Name, Reason)}
    end.

%% For bag/duplicate_bag tables: preserve every whole object for Gleam decoding.
lookup_all(Name, Key) ->
    try dets:lookup(table_name(Name), Key) of
        Results when is_list(Results) ->
            {ok, Results};
        {error, Reason} -> {error, translate_table_error(Name, Reason)}
    catch
        _:Reason -> {error, translate_table_error(Name, Reason)}
    end.

%% ── Delete ──────────────────────────────────────────────────────────────

delete_key(Name, Key) ->
    mutate(Name, fun() -> delete_key_unlocked(Name, Key) end).

delete_key_unlocked(Name, Key) ->
    try dets:delete(table_name(Name), Key) of
        ok -> {ok, nil};
        {error, Reason} -> {error, translate_table_error(Name, Reason)}
    catch
        _:Reason -> {error, translate_table_error(Name, Reason)}
    end.

delete_object(Name, Object) ->
    mutate(Name, fun() -> delete_object_unlocked(Name, Object) end).

delete_object_unlocked(Name, Object) ->
    try dets:delete_object(table_name(Name), Object) of
        ok -> {ok, nil};
        {error, Reason} -> {error, translate_table_error(Name, Reason)}
    catch
        _:Reason -> {error, translate_table_error(Name, Reason)}
    end.

delete_all(Name) ->
    mutate(Name, fun() -> delete_all_unlocked(Name) end).

delete_all_unlocked(Name) ->
    try
        %% Native delete-all can poison a read-only handle before rejecting it.
        case dets:info(table_name(Name), access) of
            read -> {error, {access_mode, dets:info(table_name(Name), filename)}};
            _ -> dets:delete_all_objects(table_name(Name))
        end
    of
        ok -> {ok, nil};
        {error, Reason} -> {error, translate_table_error(Name, Reason)}
    catch
        _:Reason -> {error, translate_table_error(Name, Reason)}
    end.

%% ── Query ───────────────────────────────────────────────────────────────

member(Name, Key) ->
    try dets:member(table_name(Name), Key) of
        true -> {ok, true};
        false -> {ok, false};
        {error, Reason} -> {error, translate_table_error(Name, Reason)}
    catch
        _:Reason -> {error, translate_table_error(Name, Reason)}
    end.

fold(Name, Callback, Initial) ->
    AccTag = make_ref(),
    AbortTag = make_ref(),
    CallbackExceptionTag = make_ref(),
    WrappedCallback = fun(Entry, {AccTag0, Acc}) when AccTag0 =:= AccTag ->
        try Callback(Entry, Acc) of
            {error, _} = Error -> throw({AbortTag, Error});
            Result -> {AccTag, Result}
        catch
            Class:Reason:Stacktrace ->
                throw({CallbackExceptionTag, Class, Reason, Stacktrace})
        end
    end,
    try dets:foldl(WrappedCallback, {AccTag, Initial}, table_name(Name)) of
        {AccTag, Result} -> {ok, Result};
        {error, Reason} -> {error, translate_table_error(Name, Reason)}
    catch
        throw:{AbortTag, Error} ->
            release_fold_fixation(Name),
            {ok, Error};
        throw:{CallbackExceptionTag, Class, Reason, Stacktrace} ->
            release_fold_fixation(Name),
            erlang:raise(Class, Reason, Stacktrace);
        error:Reason -> {error, translate_table_error(Name, Reason)};
        exit:Reason -> {error, translate_table_error(Name, Reason)};
        throw:Reason -> {error, translate_table_error(Name, Reason)}
    end.

release_fold_fixation(Name) ->
    %% OTP's traversal acquires one caller fixation before invoking callbacks.
    %% Tagged nonlocal exits skip its normal release. Drop only that reference,
    %% leaving caller acquisitions and enclosing folds intact; success needs no
    %% extra release. A callback may have closed the table, removing the fix.
    try dets:safe_fixtable(table_name(Name), false)
    catch
        error:badarg -> ok
    end.

to_list(Name) ->
    try dets:foldl(fun(Object, Acc) -> [Object | Acc] end, [], table_name(Name)) of
        {error, Reason} -> {error, translate_table_error(Name, Reason)};
        Result when is_list(Result) -> {ok, Result}
    catch
        _:Reason -> {error, translate_table_error(Name, Reason)}
    end.

%% ── Info ────────────────────────────────────────────────────────────────

%% OTP 27/29 resolve the name locally, then handle one info request: flush
%% the write cache and obtain all these fields from the resulting head.
%% No separate info/2 calls: they could observe different table states.
info(Name) ->
    try dets:info(table_name(Name)) of
        undefined -> {error, table_does_not_exist};
        {error, Reason} -> {error, translate_table_error(Name, Reason)};
        Info when is_list(Info) -> table_info(Info);
        Other -> {error, unexpected_error({dets_info, info, Other})}
    catch
        error:Reason -> {error, translate_table_error(Name, Reason)}
    end.

table_info(Info) ->
    case {lists:keyfind(file_size, 1, Info),
          lists:keyfind(size, 1, Info),
          lists:keyfind(filename, 1, Info)} of
        {{file_size, FileSize}, {size, ObjectCount}, {filename, Path}}
                when is_integer(FileSize), FileSize >= 0,
                     is_integer(ObjectCount), ObjectCount >= 0 ->
            case Path of
                _ when is_list(Path); is_binary(Path) ->
                    case filename_to_utf8(Path) of
                        {ok, FilePath} ->
                            {ok, {table_info, FileSize, ObjectCount, FilePath}};
                        {error, _} = Error -> Error
                    end;
                _ -> {error, unexpected_error({dets_info, filename, Path})}
            end;
        _ -> {error, unexpected_error({dets_info, info, Info})}
    end.

info_size(Name) ->
    info_integer(Name, size).

info_file_size(Name) ->
    info_integer(Name, file_size).

info_path(Name) ->
    try dets:info(table_name(Name), filename) of
        undefined -> {error, table_does_not_exist};
        Path when is_list(Path); is_binary(Path) -> filename_to_utf8(Path);
        Other -> {error, unexpected_error({dets_info, filename, Other})}
    catch
        error:Reason -> {error, translate_table_error(Name, Reason)}
    end.

info_integer(Name, Item) ->
    try dets:info(table_name(Name), Item) of
        undefined -> {error, table_does_not_exist};
        Value when is_integer(Value) -> {ok, Value};
        Other -> {error, unexpected_error({dets_info, Item, Other})}
    catch
        error:Reason -> {error, translate_table_error(Name, Reason)}
    end.

%% ── Utilities ───────────────────────────────────────────────────────────

is_dets_file(Path) ->
    try dets:is_dets_file(binary_to_list(Path)) of
        true -> {ok, true};
        false -> {ok, false};
        {error, Reason} -> {error, translate_error(Reason)}
    catch
        _:Reason -> {error, translate_error(Reason)}
    end.

update_counter(Name, Key, Increment) ->
    %% Counter's typed boundary has its own table-error envelope. Do not feed
    %% an already translated mutation result back through error translation.
    try coordinated({mutation, table_name(Name)},
                    fun() -> validate_counter(Name, Key, Increment) end)
    catch
        error:{slate_dets_coordination_unavailable, _} = Reason ->
            {error, update_counter_table_error(Name, Reason)}
    end.

validate_counter(Name, Key, Increment) ->
    %% OTP accepts floats and mutates them before returning a float. Check
    %% first, requiring an exact key/value pair, under the same gate as every
    %% Slate writer and close. Retain the native atomic increment rather than
    %% replacing it with lookup/insert.
    %% Read-only tables must retain OTP's access/storage-error precedence.
    case dets:info(table_name(Name), access) of
        read -> update_counter_unlocked(Name, Key, Increment);
        _ ->
            case lookup(Name, Key) of
                {ok, {_, Value}} when is_integer(Value) ->
                    update_counter_unlocked(Name, Key, Increment);
                {ok, _} -> {error, ffi_counter_value_not_integer};
                {error, Reason} ->
                    {error, update_counter_translated_error(Reason)}
            end
    end.

update_counter_unlocked(Name, Key, Increment) ->
    try dets:update_counter(table_name(Name), Key, Increment) of
        NewValue when is_integer(NewValue) -> {ok, NewValue};
        {error, Reason} -> {error, update_counter_table_error(Name, Reason)};
        Other -> {error, update_counter_table_error(Name, {update_counter, Other})}
    catch
        error:badarg -> classify_update_counter_badarg(Name, Key);
        error:Reason -> {error, update_counter_table_error(Name, Reason)}
    end.

classify_update_counter_badarg(Name, Key) ->
    case info_integer(Name, size) of
        {error, table_does_not_exist} ->
            {error, update_counter_translated_error(table_does_not_exist)};
        {ok, _} ->
            classify_update_counter_lookup(Name, Key);
        {error, Reason} ->
            {error, update_counter_translated_error(Reason)}
    end.

classify_update_counter_lookup(Name, Key) ->
    try dets:lookup(table_name(Name), Key) of
        [] ->
            {error, update_counter_translated_error(not_found)};
        [{_, Value} | _] when is_integer(Value) ->
            {error, update_counter_table_error(Name, update_counter_badarg)};
        [{_, _} | _] ->
            {error, ffi_counter_value_not_integer};
        {error, Reason} ->
            {error, update_counter_table_error(Name, Reason)};
        Other ->
            {error, update_counter_table_error(Name, {update_counter_lookup, Other})}
    catch
        error:Reason -> {error, update_counter_table_error(Name, Reason)}
    end.

update_counter_table_error(Name, Reason) ->
    {ffi_table_error, translate_table_error(Name, Reason)}.

update_counter_translated_error(Reason) ->
    {ffi_table_error, Reason}.

%% ── Error translation ──────────────────────────────────────────────────
%% Internal translation shared by every operation (also exercised by tests).
%% Gleam payload variants are tuples; Option(String) is none | {some, Binary}.

translate_error(not_found) -> not_found;
translate_error(key_already_present) -> key_already_present;
translate_error(not_a_dets_file) ->
    contextual_error(not_a_dets_file, none, not_a_dets_file);
translate_error(needs_repair) ->
    contextual_error(needs_repair, none, needs_repair);
translate_error({file_error, Path, Reason} = Error) ->
    case file_error_kind(Reason) of
        unexpected -> unexpected_error(Error);
        Kind -> contextual_file_error(Kind, Path, Reason)
    end;
translate_error({access_mode, Path}) ->
    contextual_file_error(access_denied, Path, access_mode);
translate_error({type_mismatch, Path}) ->
    contextual_file_error(type_mismatch, Path, type_mismatch);
translate_error({keypos_mismatch, Path}) ->
    contextual_file_error(type_mismatch, Path, keypos_mismatch);
translate_error({incompatible_arguments, Path}) when is_binary(Path); is_list(Path) ->
    contextual_file_error(already_open, Path, incompatible_arguments);
translate_error({incompatible_arguments, Context}) ->
    contextual_error(already_open, none, {incompatible_arguments, Context});
translate_error(incompatible_arguments) ->
    contextual_error(already_open, none, incompatible_arguments);
translate_error(badarg) -> table_does_not_exist;
translate_error({no_such_table, _}) -> table_does_not_exist;
translate_error({no_more_space_on_file, Path}) ->
    contextual_file_error(file_size_limit_exceeded, Path, no_more_space_on_file);
translate_error(no_available_table_name) -> table_name_pool_exhausted;
translate_error({not_a_dets_file, Path}) ->
    contextual_file_error(not_a_dets_file, Path, not_a_dets_file);
translate_error({needs_repair, Path}) ->
    contextual_file_error(needs_repair, Path, needs_repair);
translate_error({slate_dets_lifetime_unavailable, _Reason} = Error) ->
    unexpected_error(Error);
translate_error({slate_dets_coordination_unavailable, _Reason} = Error) ->
    unexpected_error(Error);
translate_error({error, Reason}) -> translate_error(Reason);
%% Preserve the known OTP file-error envelope, not arbitrary two-tuples.
translate_error({{file_error, _, _} = Reason, _Context}) -> translate_error(Reason);
translate_error(Reason) ->
    unexpected_error(Reason).

%% Unwrap only the known OTP error envelope for classification. Keep the
%% original reason in the context, including nested {error, Reason} tuples.
file_error_kind(enoent) -> file_not_found;
file_error_kind(eacces) -> access_denied;
file_error_kind({error, einval}) -> access_denied;
file_error_kind(efbig) -> file_size_limit_exceeded;
file_error_kind({error, Reason}) -> file_error_kind(Reason);
file_error_kind(_) -> unexpected.

contextual_file_error(Kind, Path, Reason) when is_binary(Path); is_list(Path) ->
    case filename_to_binary(Path) of
        {ok, Filename} -> contextual_error(Kind, {some, Filename}, Reason);
        {error, Encoding} ->
            %% Do not replace the original storage failure with only the
            %% conversion failure: both the raw path and reason are evidence.
            unexpected_error({filename_encoding, Path, Encoding, {file_error, Path, Reason}})
    end;
contextual_file_error(Kind, undefined, Reason) ->
    contextual_error(Kind, none, Reason);
contextual_file_error(Kind, {From, To}, Reason) ->
    %% dets_utils:rename/2 reports both filenames. Neither alone identifies
    %% the failure, so retain the complete diagnostic rather than pick one.
    contextual_error(Kind, none, {file_error, {From, To}, Reason});
contextual_file_error(_Kind, Path, Reason) ->
    unexpected_error({file_error, Path, Reason}).

contextual_error(Kind, Path, Reason) ->
    {Kind, {file_error_context, Path, format_reason(Reason)}}.

%% OTP reports Unicode code points, even when open received a legacy byte list.
filename_to_utf8(Path) ->
    case filename_to_binary(Path) of
        {ok, Filename} -> {ok, Filename};
        {error, Encoding} ->
            {error, unexpected_error({filename_encoding, Path, Encoding})}
    end.

filename_to_binary(Path) ->
    try unicode:characters_to_binary(Path) of
        Filename when is_binary(Filename) -> {ok, Filename};
        Encoding -> {error, Encoding}
    catch
        error:badarg -> {error, badarg}
    end.

table_name({slate_exclusive, Name}) -> Name;
table_name(Name) -> Name.

translate_table_error({slate_exclusive, _}, Reason) -> translate_encoded_error(true, Reason);
translate_table_error(_Name, Reason) -> translate_error(Reason).

translate_encoded_error(false, Reason) -> translate_error(Reason);
translate_encoded_error(true, Reason) -> translate_error(unicode_error_paths(Reason)).

unicode_error_paths({file_error, {From, To}, Reason}) ->
    {file_error, {unicode_error_path(From), unicode_error_path(To)}, Reason};
unicode_error_paths({file_error, Path, Reason}) ->
    {file_error, unicode_error_path(Path), Reason};
unicode_error_paths({Kind, Path}) when (is_list(Path) orelse is_binary(Path)),
                                     (Kind =:= access_mode orelse Kind =:= type_mismatch orelse
                                      Kind =:= keypos_mismatch orelse Kind =:= incompatible_arguments orelse
                                      Kind =:= no_more_space_on_file orelse Kind =:= not_a_dets_file orelse
                                      Kind =:= needs_repair) ->
    {Kind, unicode_error_path(Path)};
unicode_error_paths({error, Reason}) -> {error, unicode_error_paths(Reason)};
unicode_error_paths(Reason) -> Reason.

unicode_error_path(Path) when is_list(Path); is_binary(Path) ->
    case filename_to_binary(Path) of
        {ok, Filename} -> Filename;
        %% Keep raw evidence for contextual_file_error/3, which checks it.
        {error, _Encoding} -> Path
    end;
unicode_error_path(Path) -> Path.

unexpected_error(Reason) ->
    {unexpected_error, format_reason(Reason)}.

format_reason(Reason) ->
    unicode:characters_to_binary(io_lib:format("~p", [Reason])).
