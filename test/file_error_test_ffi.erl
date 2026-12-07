-module(file_error_test_ffi).
-export([absolute_path/1, file_errors/1, pathless_errors/0, unknown_error/0, rename_error/0,
         unicode_rename_error/0, invalid_filename_errors/0, unmatched_errors/0,
         exclusive_nul_open_errors/0]).

absolute_path(Path) ->
    unicode:characters_to_binary(slate_dets_ffi:canonicalize_path(Path)).

%% Exercise known OTP envelopes, including shapes that are difficult to
%% reproduce on disk (permissions under root and the 2 GB allocator limit).
file_errors(Path) ->
    Cases = [
        {{file_error, Path, enoent}, <<"file_not_found">>, <<"enoent">>},
        {{error, {file_error, unicode:characters_to_list(Path), {error, enoent}}},
            <<"file_not_found">>, <<"{error,enoent}">>},
        {{file_error, Path, eacces}, <<"access_denied">>, <<"eacces">>},
        {{file_error, Path, {error, eacces}}, <<"access_denied">>, <<"{error,eacces}">>},
        {{error, {file_error, Path, {error, {error, eacces}}}},
            <<"access_denied">>, <<"{error,{error,eacces}}">>},
        {{{file_error, Path, {error, eacces}}, []},
            <<"access_denied">>, <<"{error,eacces}">>},
        {{file_error, Path, {error, einval}}, <<"access_denied">>, <<"{error,einval}">>},
        {{access_mode, Path}, <<"access_denied">>, <<"access_mode">>},
        {{type_mismatch, Path}, <<"type_mismatch">>, <<"type_mismatch">>},
        {{incompatible_arguments, Path}, <<"already_open">>, <<"incompatible_arguments">>},
        {{error, {incompatible_arguments, unicode:characters_to_list(Path)}},
            <<"already_open">>, <<"incompatible_arguments">>},
        {{error, {keypos_mismatch, Path}}, <<"type_mismatch">>, <<"keypos_mismatch">>},
        {{error, {needs_repair, Path}}, <<"needs_repair">>, <<"needs_repair">>},
        {{not_a_dets_file, Path}, <<"not_a_dets_file">>, <<"not_a_dets_file">>},
        {{file_error, Path, efbig}, <<"file_size_limit_exceeded">>, <<"efbig">>},
        {{file_error, Path, {error, efbig}},
            <<"file_size_limit_exceeded">>, <<"{error,efbig}">>},
        {{error, {no_more_space_on_file, Path}},
            <<"file_size_limit_exceeded">>, <<"no_more_space_on_file">>}
    ],
    [{slate_dets_ffi:translate_error(Reason), Code, Detail} || {Reason, Code, Detail} <- Cases].

pathless_errors() ->
    [slate_dets_ffi:translate_error(Reason) || Reason <- [
        not_a_dets_file, {error, needs_repair}, {file_error, undefined, eacces},
        {error, incompatible_arguments},
        {incompatible_arguments, slate_context_table},
        badarg, {no_such_table, slate_context_missing_table}
    ]].

unknown_error() ->
    slate_dets_ffi:translate_error({file_error, <<"private.dets">>, {error, enospc}}).

rename_error() ->
    slate_dets_ffi:translate_error({file_error, {"old.dets", "new.dets"}, eacces}).

unicode_rename_error() ->
    slate_dets_ffi:translate_error({file_error, {"café.dets", "résumé.dets"}, eacces}).

invalid_filename_errors() ->
    [slate_dets_ffi:translate_error({file_error, Path, enoent}) ||
        Path <- [<<255>>, <<195>>, [16#110000]]].

%% Even an otherwise recognised atom is not a recognised error envelope.
%% Expected text includes every part of the unmatched diagnostic tuple.
unmatched_errors() ->
    [begin
         {slate_dets_ffi:translate_error(Error),
          unicode:characters_to_binary(io_lib:format("~p", [Reason]))}
     end || Reason <- [
         {unknown_reason, {retained_context, <<"private.dets">>}},
         {badarg, {retained_context, 181}},
         {not_found, <<"retained_context">>},
         {{unknown_reason, nested_reason}, {retained_context, 181}}
     ], Error <- [Reason, {error, Reason}]].

%% Exercise the exclusive open FFI directly, without a native lock/session.
%% No filename containing NUL can be opened; an accidental success is closed
%% before failing the fixture so a regression cannot leak a caller-owned table.
exclusive_nul_open_errors() ->
    [case Open(<<"test_exclusive_nul", 0, ".dets">>, no_repair, read_write) of
         {error, Error} -> Error;
         {ok, Reference} ->
             {ok, nil} = slate_dets_ffi:close(Reference),
             error(exclusive_nul_open_succeeded)
     end || Open <- [fun slate_dets_ffi:open_exclusive_set/3,
                     fun slate_dets_ffi:open_exclusive_bag/3,
                     fun slate_dets_ffi:open_exclusive_duplicate_bag/3]].
