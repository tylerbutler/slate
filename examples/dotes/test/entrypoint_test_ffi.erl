-module(entrypoint_test_ffi).
-export([exercise/2, run/2, port/2, start_web/1, start_tui/1, columns/0, rows/0,
         command/1, load/0, open/0, cli_outcomes/1, cli_actual_output/1, cli_main/2,
         close_cli/1, halt_cli/1]).

%% Disposable-VM tests of the real public main functions. Input and lifecycle
%% boundaries are instrumented; no dispatch logic or Store is forged.
exercise(cli_commands, Directory) ->
    ok = application:set_env(dotes_entrypoint_test, directory, Directory),
    %% Rewrite only the two CLI input boundaries, not Store or dispatch logic.
    patch(dotes),
    nil = store_fault_cases:cli_commands(Directory),
    nil;
exercise(Mode, Directory) ->
    ok = application:set_env(dotes_entrypoint_test, directory, Directory),
    ok = application:set_env(dotes_entrypoint_test, mode, Mode),
    {ok, Listener} = gen_tcp:listen(0, [{ip, {127,0,0,1}}, {active, false}]),
    {ok, {_, Port}} = inet:sockname(Listener),
    ok = application:set_env(dotes_entrypoint_test, port,
                            case Mode of web_busy -> Port; _ -> 0 end),
    try
        lists:foreach(fun patch/1, ['dotes@web', 'dotes@tui', 'shore@internal']),
        lists:foreach(fun(Trap) -> exercise_main(Mode, Directory, Trap) end,
                      [false, true]),
        nil
    after
        gen_tcp:close(Listener)
    end.

patch(Module) ->
    {module, Module} = code:ensure_loaded(Module),
    Beam = code:which(Module),
    {ok, {Module, [{abstract_code, {raw_abstract_v1, Forms}}]}} =
        beam_lib:chunks(Beam, [abstract_code]),
    {ok, Module, Binary} = compile:forms(rewrite(Forms), [binary]),
    {module, Module} = code:load_binary(Module, Beam, Binary).

rewrite({remote, L, {atom, ML, Module}, {atom, FL, Function}} = Original) ->
    Replacement = case {Module, Function} of
        {'dotes@lifecycle', run} -> run;
        {mist, port} -> port;
        {mist, start} -> start_web;
        {shore, start} -> start_tui;
        {io, columns} -> columns;
        {io, rows} -> rows;
        {argv, load} -> load;
        {'dotes@store', open} -> open;
        {'dotes@store', close} -> close_cli;
        {erlang, halt} -> halt_cli;
        _ -> none
    end,
    case Replacement of
        none -> Original;
        _ -> {remote, L, {atom, ML, ?MODULE}, {atom, FL, Replacement}}
    end;
rewrite(Tuple) when is_tuple(Tuple) ->
    list_to_tuple([rewrite(Element) || Element <- tuple_to_list(Tuple)]);
rewrite(List) when is_list(List) -> [rewrite(Element) || Element <- List];
rewrite(Value) -> Value.

load() ->
    %% argv 1.0.2 Argv is {argv, Runtime, Program, Arguments}. Keep the real
    %% runtime/program fields; only the test command arguments change.
    {argv, Runtime, Program, _} = argv:load(),
    {ok, Arguments} = application:get_env(dotes_entrypoint_test, arguments),
    {argv, Runtime, Program, Arguments}.

open() ->
    {ok, Directory} = application:get_env(dotes_entrypoint_test, directory),
    'dotes@store':open_in(Directory).

close_cli(Store) ->
    Result = 'dotes@store':close(Store),
    case application:get_env(dotes_entrypoint_test, cli_case) of
        undefined -> Result;
        {ok, Case} ->
            %% Count completed calls, not merely entry into the close function.
            put(cli_closes, get(cli_closes) + 1),
            case Case of
                close_failure -> injected_close(Result);
                command_and_close_failure -> injected_close(Result);
                _ -> Result
            end
    end.

injected_close({ok, nil}) ->
    %% A typed Store.Error, after actual cleanup. No opaque handle is forged.
    {error, {storage, {unexpected_error, <<"test close failure">>}}}.

halt_cli(Status) ->
    {ok, Case} = application:get_env(dotes_entrypoint_test, cli_case),
    1 = expected_status(Case),
    1 = Status,
    verify_cli_cleanup(Case),
    %% Not a fake exit or return-only assertion: terminate this OS process.
    erlang:halt(Status).

cli_main(Case, Directory) ->
    ok = application:set_env(dotes_entrypoint_test, directory, Directory),
    ok = application:set_env(dotes_entrypoint_test, cli_case, Case),
    ok = application:set_env(dotes_entrypoint_test, arguments, cli_arguments(Case)),
    put(cli_closes, 0),
    Fault = case Case of real_close_failure -> cleanup_failures; _ -> none end,
    nil = store_test_ffi:install(Fault),
    case Case of
        open_failure ->
            ok = filelib:ensure_dir(filename:join(Directory, "notes.dets")),
            ok = file:write_file(filename:join(Directory, "notes.dets"), <<"not DETS">>);
        legacy_edit ->
            {ok, Store} = open(),
            {ok, 1} = 'dotes@store':create_note(Store, <<"original">>, <<"before">>),
            {ok, nil} = 'dotes@store':close(Store),
            SeedCloses = four_closes(),
            SeedCloses = store_test_ffi:close_attempts();
        Output when Output =:= output_list; Output =:= output_detail;
                    Output =:= output_tag_added; Output =:= output_tag_removed;
                    Output =:= output_invalid_id ->
            seed_cli_output(Output);
        Malformed when Malformed =:= mixed_list; Malformed =:= malformed_list;
                       Malformed =:= delete_malformed ->
            seed_cli_malformed(Malformed, Directory);
        _ -> ok
    end,
    patch(dotes),
    nil = dotes:main(),
    %% A failed main returning Nil is a failure, even if it printed an error.
    0 = expected_status(Case),
    verify_cli_cleanup(Case),
    erlang:halt(0).

cli_arguments(invalid_id) -> [<<"show">>, <<"not-an-id">>];
cli_arguments(command_failure) -> [<<"show">>, <<"19">>];
cli_arguments(command_and_close_failure) -> [<<"show">>, <<"19">>];
cli_arguments(numeric_create) -> [<<"create">>, <<"1">>, <<"numeric body">>];
cli_arguments(legacy_create) -> [<<"save">>, <<"legacy title">>, <<"legacy body">>];
cli_arguments(legacy_edit) -> [<<"save">>, <<"1">>, <<"after">>];
cli_arguments(help) -> [];
cli_arguments(mixed_list) -> [<<"show">>];
cli_arguments(malformed_list) -> [<<"show">>];
cli_arguments(delete_malformed) -> [<<"delete">>, <<"19">>];
cli_arguments(delete_absent) -> [<<"delete">>, <<"19">>];
cli_arguments(output_list) -> [<<"show">>];
cli_arguments(output_detail) -> [<<"show">>, <<"1">>];
cli_arguments(output_tag_added) -> [<<"tag">>, <<"1">>, output_payload(<<"added">>)];
cli_arguments(output_tag_removed) -> [<<"tag">>, <<"1">>, output_payload(<<"tag">>)];
cli_arguments(output_invalid_id) -> [<<"show">>, output_payload(<<"invalid">>)];
cli_arguments(Case) when Case =:= open_failure; Case =:= close_failure;
                         Case =:= real_close_failure; Case =:= empty_list -> [<<"show">>].

expected_status(Case) when Case =:= numeric_create; Case =:= legacy_create;
                           Case =:= legacy_edit; Case =:= help;
                           Case =:= empty_list; Case =:= output_list;
                           Case =:= output_detail; Case =:= output_tag_added;
                           Case =:= output_tag_removed;
                           Case =:= delete_malformed -> 0;
expected_status(_) -> 1.

four_closes() ->
    [<<"history.dets">>, <<"tags.dets">>, <<"notes.dets">>, <<"counter.dets">>].

verify_cli_cleanup(Case) ->
    %% Runs in the original main caller, still alive, immediately before halt
    %% (or after a successful Nil return). Never retry acquisition.
    ExpectedCalls = case Case of
        invalid_id -> 0;
        output_invalid_id -> 0;
        open_failure -> 0;
        help -> 0;
        _ -> 1
    end,
    ExpectedCalls = get(cli_closes),
    ExpectedAttempts = case Case of
        invalid_id -> [];
        output_invalid_id -> [];
        open_failure -> [<<"counter.dets">>];
        help -> [];
        _ -> four_closes()
    end,
    ExpectedAttempts = store_test_ffi:close_attempts(),
    {ok, Directory} = application:get_env(dotes_entrypoint_test, directory),
    case Case of
        open_failure ->
            %% Remove only the deliberate corrupt fixture, after failed open
            %% has unwound counter. Reopen proves that unwind was explicit.
            ok = file:delete(filename:join(Directory, "notes.dets"));
        _ -> ok
    end,
    case Case of
        real_close_failure ->
            %% Real close faults quarantine tags/history until VM exit. Prove
            %% all four closes were attempted, without manually unlocking them.
            {error, {sessions, [{session_issue, tags,
                {acquisition_failed, busy}}]}} = open(),
            [<<"notes.dets">>, <<"counter.dets">>] =
                store_test_ffi:close_attempts();
        _ ->
            {ok, Store} = open(),
            verify_cli_note(Case, Store),
            {ok, nil} = 'dotes@store':close(Store),
            ReopenedCloses = four_closes(),
            ReopenedCloses = store_test_ffi:close_attempts()
    end,
    %% Independent evidence survives real halt; assertions cannot be hidden by
    %% teardown releasing locks. Only this disposable directory is written.
    ok = file:write_file(filename:join(Directory, "cli-verified"),
                         term_to_binary({Case, ExpectedCalls, ExpectedAttempts})).

verify_cli_note(numeric_create, Store) ->
    {ok, {note, <<"1">>, <<"numeric body">>, _}} =
        'dotes@store':get_note(Store, 1);
verify_cli_note(legacy_create, Store) ->
    {ok, {note, <<"legacy title">>, <<"legacy body">>, _}} =
        'dotes@store':get_note(Store, 1);
verify_cli_note(legacy_edit, Store) ->
    {ok, {note, <<"original">>, <<"after">>, _}} =
        'dotes@store':get_note(Store, 1),
    {ok, [{revision, <<"before">>, _}]} = 'dotes@store':get_history(Store, 1);
verify_cli_note(Case, Store) when Case =:= mixed_list;
                                Case =:= malformed_list;
                                Case =:= delete_malformed;
                                Case =:= delete_absent ->
    case Case of
        Valid when Valid =:= mixed_list; Valid =:= delete_malformed ->
            {ok, {note, <<"readable title">>, <<"readable body">>, _}} =
                'dotes@store':get_note(Store, 1),
            {ok, [<<"kept">>]} = 'dotes@store':get_tags(Store, 1),
            {ok, [{revision, <<"before">>, _}]} =
                'dotes@store':get_history(Store, 1);
        _ -> ok
    end,
    case Case of
        Deleted when Deleted =:= delete_malformed; Deleted =:= delete_absent ->
            {error, {storage, not_found}} = 'dotes@store':get_note(Store, 19),
            {ok, []} = 'dotes@store':get_tags(Store, 19),
            {ok, []} = 'dotes@store':get_history(Store, 19);
        _ ->
            {error, {storage, {decode_errors, [_ | _]}}} =
                'dotes@store':get_note(Store, 19)
    end;
verify_cli_note(Case, Store) when Case =:= output_list; Case =:= output_detail;
                                Case =:= output_tag_added;
                                Case =:= output_tag_removed;
                                Case =:= output_invalid_id ->
    %% Exact decoded values, including timestamps and raw controls, must survive
    %% display. Tag commands may change only the intended raw tag membership.
    {ok, {Note, History, Tags}} =
        application:get_env(dotes_entrypoint_test, output_snapshot),
    {ok, Note} = 'dotes@store':get_note(Store, 1),
    {ok, History} = 'dotes@store':get_history(Store, 1),
    ExpectedTags = case Case of
        output_tag_added -> lists:sort([output_payload(<<"added">>) | Tags]);
        output_tag_removed -> lists:delete(output_payload(<<"tag">>), Tags);
        _ -> Tags
    end,
    {ok, ActualTags} = 'dotes@store':get_tags(Store, 1),
    ExpectedTags = lists:sort(ActualTags);
verify_cli_note(_, _) -> ok.

%% Regression support for #156 (not a production sanitizer). These assertions
%% deliberately observe real OS output and fail while CLI values print raw.
%% The existing cli_vm owns the child, timeout, exit proof and fixture cleanup.
%% String -> Nil is the only new Gleam boundary; assertion failures stay failures.
cli_actual_output(Directory) ->
    Cases = [output_list, output_detail, output_tag_added, output_tag_removed,
             output_invalid_id],
    lists:foreach(fun(Case) ->
        Path = filename:absname(filename:join(Directory, atom_to_list(Case))),
        cli_vm(Case, Path, fun(Stdout, Stderr) ->
            assert_safe_cli_stream(Stdout),
            assert_safe_cli_stream(Stderr),
            assert_actual_cli_output(Case, Stdout, Stderr)
        end)
    end, Cases),
    cleanup_cli_directory(Directory),
    nil.

seed_cli_output(_Case) ->
    {ok, Store} = open(),
    {ok, 1} = 'dotes@store':create_note(
        Store, output_payload(<<"title">>), output_payload(<<"revision">>)),
    {ok, nil} = 'dotes@store':update_note(Store, 1, output_payload(<<"body">>)),
    {ok, true} = 'dotes@store':toggle_tag(Store, 1, output_payload(<<"tag">>)),
    {ok, true} = 'dotes@store':toggle_tag(Store, 1, <<"kept café 世界 🙂"/utf8>>),
    {ok, Note} = 'dotes@store':get_note(Store, 1),
    {ok, History} = 'dotes@store':get_history(Store, 1),
    {ok, Tags} = 'dotes@store':get_tags(Store, 1),
    ok = application:set_env(dotes_entrypoint_test, output_snapshot,
                             {Note, History, lists:sort(Tags)}),
    {ok, nil} = 'dotes@store':close(Store),
    SeedCloses = four_closes(),
    SeedCloses = store_test_ffi:close_attempts().

output_payload(Label) ->
    %% Every forbidden C0 codepoint (including NUL/CR/ESC), DEL and every C1
    %% codepoint. LF/tab and multibyte normal Unicode must remain unchanged.
    Controls = unicode:characters_to_binary(
        lists:seq(0, 8) ++ lists:seq(11, 31) ++ lists:seq(127, 159)),
    <<Label/binary, " café 世界 🙂\n\t"/utf8, Controls/binary, " end">>.

visible_output_payload(Label) ->
    %% Independent explicit oracle: lowercase hex, not a production formatter.
    <<Label/binary, " café 世界 🙂\n\t"/utf8,
      "\\x00\\x01\\x02\\x03\\x04\\x05\\x06\\x07\\x08"
      "\\x0b\\x0c\\x0d\\x0e\\x0f"
      "\\x10\\x11\\x12\\x13\\x14\\x15\\x16\\x17\\x18\\x19"
      "\\x1a\\x1b\\x1c\\x1d\\x1e\\x1f"
      "\\x7f\\x80\\x81\\x82\\x83\\x84\\x85\\x86\\x87\\x88\\x89"
      "\\x8a\\x8b\\x8c\\x8d\\x8e\\x8f"
      "\\x90\\x91\\x92\\x93\\x94\\x95\\x96\\x97\\x98\\x99"
      "\\x9a\\x9b\\x9c\\x9d\\x9e\\x9f end">>.

assert_safe_cli_stream(Stream) ->
    nomatch = binary:match(Stream, <<27>>),
    %% Scan Unicode codepoints, not UTF-8 continuation bytes: normal Unicode
    %% legitimately contains bytes in the C1 range. Invalid UTF-8 also fails.
    Codepoints = unicode:characters_to_list(Stream),
    true = is_list(Codepoints),
    [] = [C || C <- Codepoints,
               (C < 32 andalso C =/= 10 andalso C =/= 9) orelse
               (C >= 127 andalso C =< 159)].

assert_actual_cli_output(output_invalid_id, Stdout, Stderr) ->
    <<>> = Stdout,
    Id = visible_output_payload(<<"invalid">>),
    Expected = <<"Error: '", Id/binary, "' is not a valid note ID\n">>,
    Expected = Stderr;
assert_actual_cli_output(Case, Stdout, Stderr) ->
    <<>> = Stderr,
    case Case of
        output_list ->
            assert_output_contains(Stdout, <<"Notes:\n  #1  ">>),
            Title = visible_output_payload(<<"title">>),
            assert_output_contains(Stdout, <<Title/binary, "  (">>);
        output_detail ->
            assert_output_contains(Stdout, <<"Note #1\n">>),
            Title = visible_output_payload(<<"title">>),
            Body = visible_output_payload(<<"body">>),
            Tag = visible_output_payload(<<"tag">>),
            Revision = visible_output_payload(<<"revision">>),
            assert_output_contains(Stdout, <<"Title:   ", Title/binary, "\n">>),
            assert_output_contains(Stdout, <<"Body:    ", Body/binary, "\n">>),
            assert_output_contains(Stdout, <<"Tags:    ">>),
            assert_output_contains(Stdout, Tag),
            assert_output_contains(Stdout, <<"kept café 世界 🙂"/utf8>>),
            assert_output_contains(Stdout, <<"History (1 revisions):\n">>),
            assert_output_contains(Stdout, <<"] ", Revision/binary, "\n">>);
        output_tag_added ->
            Tag = visible_output_payload(<<"added">>),
            Expected = <<"✓ Added tag '"/utf8, Tag/binary, "' to note #1\n">>,
            Expected = Stdout;
        output_tag_removed ->
            Tag = visible_output_payload(<<"tag">>),
            Expected = <<"✓ Removed tag '"/utf8, Tag/binary, "' from note #1\n">>,
            Expected = Stdout
    end.

assert_output_contains(Output, Expected) ->
    true = binary:match(Output, Expected) =/= nomatch.

%% #198: valid data goes through the real store. Only malformed fixtures use
%% native DETS, after explicit session cleanup, never forged opaque handles.
seed_cli_malformed(Case, Directory) ->
    {ok, Store} = open(),
    case Case of
        malformed_list -> ok;
        _ ->
            {ok, 1} = 'dotes@store':create_note(
                Store, <<"readable title">>, <<"before">>),
            {ok, nil} = 'dotes@store':update_note(Store, 1, <<"readable body">>),
            {ok, true} = 'dotes@store':toggle_tag(Store, 1, <<"kept">>)
    end,
    {ok, nil} = 'dotes@store':close(Store),
    SeedCloses = four_closes(),
    SeedCloses = store_test_ffi:close_attempts(),
    with_cli_fixture(Directory, "notes.dets", set, fun(Table) ->
        ok = dets:insert(Table, {19, {other, <<"private-malformed-title">>,
                                    <<"private-malformed-body">>, 1}})
    end),
    case Case of
        delete_malformed ->
            with_cli_fixture(Directory, "tags.dets", bag, fun(Table) ->
                ok = dets:insert(Table, {19, {other, <<"private-malformed-tag">>}})
            end),
            with_cli_fixture(Directory, "history.dets", duplicate_bag, fun(Table) ->
                ok = dets:insert(
                    Table, {19, {other, <<"private-malformed-history">>, 1}})
            end);
        _ -> ok
    end.

with_cli_fixture(Directory, File, Type, Run) ->
    Path = unicode:characters_to_list(filename:join(Directory, File)),
    {ok, Table} = dets:open_file(dotes_cli_malformed_fixture,
        [{file, Path}, {type, Type}, {keypos, 1}, {repair, false}]),
    try Run(Table)
    after ok = dets:close(Table)
    end.

cli_outcomes(Directory) ->
    Cases = [invalid_id, open_failure, command_failure, close_failure,
             command_and_close_failure, real_close_failure, numeric_create,
             legacy_edit, legacy_create, help, empty_list, mixed_list,
             malformed_list, delete_malformed, delete_absent],
    lists:foreach(fun(Case) ->
        Path = filename:absname(filename:join(Directory, atom_to_list(Case))),
        cli_vm(Case, Path, fun(Stdout, Stderr) ->
            assert_cli_output(Case, Stdout, Stderr)
        end)
    end, Cases),
    cleanup_cli_directory(Directory),
    nil.

cleanup_cli_directory(Path) ->
    case file:del_dir_r(Path) of
        ok -> ok;
        {error, enoent} -> ok;
        Error -> error({fixture_cleanup_failed, Path, Error})
    end.

assert_cli_output(Case, Stdout, Stderr) ->
    Missing = <<"Error: No value was found for the requested key.\n">>,
    Close = <<"Error closing store: An unexpected DETS error occurred.\n">>,
    Empty = <<"No notes yet.">>,
    case Case of
        invalid_id ->
            <<>> = Stdout,
            <<"Error: 'not-an-id' is not a valid note ID\n">> = Stderr;
        open_failure ->
            <<>> = Stdout,
            true = binary:match(Stderr, <<"Error opening store:">>) =/= nomatch;
        command_failure -> <<>> = Stdout, Missing = Stderr;
        delete_absent -> <<>> = Stdout, Missing = Stderr;
        delete_malformed ->
            <<>> = Stderr,
            <<"✓ Deleted note #19\n"/utf8>> = Stdout;
        Listing when Listing =:= mixed_list; Listing =:= malformed_list ->
            case Listing of
                mixed_list ->
                    assert_output_contains(Stdout, <<"Notes:\n  #1  readable title  (">>),
                    nomatch = binary:match(Stdout, <<"No readable notes.">>);
                malformed_list ->
                    <<"No readable notes.\n">> = Stdout
            end,
            nomatch = binary:match(Stdout, Empty),
            nomatch = binary:match(Stdout, <<"#19">>),
            nomatch = binary:match(Stdout, <<"Malformed note records:">>),
            assert_output_contains(Stderr, <<"Malformed note records: 1.">>),
            assert_output_contains(Stderr, <<"dotes delete <id>">>),
            assert_output_contains(Stderr, <<"known ID">>),
            nomatch = binary:match(Stdout, <<"private-malformed-">>),
            nomatch = binary:match(Stderr, <<"private-malformed-">>);
        close_failure ->
            true = binary:match(Stdout, Empty) =/= nomatch,
            Close = Stderr;
        command_and_close_failure ->
            <<>> = Stdout,
            Combined = <<Missing/binary, Close/binary>>,
            Combined = Stderr;
        real_close_failure ->
            <<"No notes yet. Create one with: dotes create \"Title\" \"Body\"\n">>
                = Stdout,
            true = binary:match(Stderr, <<"Error closing store:">>) =/= nomatch,
            true = binary:match(Stderr, <<"history:">>) =/= nomatch,
            true = binary:match(Stderr, <<"tags:">>) =/= nomatch;
        Create when Create =:= numeric_create; Create =:= legacy_create ->
            <<>> = Stderr,
            <<"✓ Created note #1\n"/utf8>> = Stdout;
        legacy_edit ->
            <<>> = Stderr,
            <<"✓ Updated note #1\n"/utf8>> = Stdout;
        help ->
            <<>> = Stderr,
            true = binary:match(Stdout, <<"Usage:">>) =/= nomatch;
        empty_list ->
            <<>> = Stderr,
            true = binary:match(Stdout, Empty) =/= nomatch
    end.

%% Node is already a repository tool. Its child_process pipes capture the real
%% OS streams separately, without replacing Gleam IO or merging stderr. The
%% small line protocol is test-only; argv is passed directly, never via a shell.
cli_vm(Case, Directory, Check) ->
    %% Gleam strings are binaries; port environment values require charlists.
    Path = unicode:characters_to_list(Directory),
    Erl = require_cli_executable("erl",
        os:find_executable("erl", filename:join(code:root_dir(), "bin"))),
    Paths = [unicode:characters_to_list(filename:absname(P))
             || P <- code:get_path(), filelib:is_dir(P)],
    ok = filelib:ensure_dir(filename:join(Path, "cli-verified")),
    Eval = lists:flatten(io_lib:format("entrypoint_test_ffi:cli_main(~w, ~w).",
                                      [Case, unicode:characters_to_binary(Path)])),
    Script =
        "const {spawn}=require('node:child_process');"
        "const [exe,...args]=process.argv.slice(1);"
        "const c=spawn(exe,args,{stdio:['ignore','pipe','pipe']});"
        "const timer=setTimeout(()=>c.kill('SIGKILL'),15000);"
        "process.stdin.on('data',()=>c.kill('SIGKILL'));"
        "process.stdin.on('end',()=>c.kill('SIGKILL'));"
        "const emit=(tag,b)=>{for(let i=0;i<b.length;i+=4096)"
        "process.stdout.write(tag+b.subarray(i,i+4096).toString('base64')+'\\n');};"
        "c.stdout.on('data',b=>emit('O',b));"
        "c.stderr.on('data',b=>emit('E',b));"
        "c.on('error',e=>emit('E',Buffer.from(String(e))));"
        "c.on('close',(code,signal)=>{clearTimeout(timer);"
        "process.stdin.destroy();process.stdout.write('C\\n');"
        "process.exitCode=signal?124:(code===null?125:code);});",
    Node = require_cli_executable("node", os:find_executable("node")),
    Port = open_port({spawn_executable, Node},
        [binary, exit_status, use_stdio, {line, 65536},
         {cd, Path}, {env, [{"ERL_CRASH_DUMP", filename:join(Path, "erl_crash.dump")}]},
         {args, ["-e", Script, Erl, "+S", "2:2", "+A", "1", "-noshell",
                 "-pa"] ++ Paths ++ ["-eval", Eval]}]),
    try
        true = unlink(Port),
        {Status, Stdout, Stderr} =
            cli_vm_output(Port, [], [],
                          erlang:monotonic_time(millisecond) + 25000),
        ExpectedStatus = expected_status(Case),
        ExpectedStatus = Status,
        {ok, Proof} = file:read_file(filename:join(Path, "cli-verified")),
        {Case, _, _} = binary_to_term(Proof, [safe]),
        Check(Stdout, Stderr)
    after
        %% Covers collection failures and assertions as well as successful halt.
        %% A failed confirmation raises before deletion, preserving sidecars.
        finish_cli_vm(Port, Path),
        cleanup_cli_directory(Path)
    end.

require_cli_executable(Name, false) ->
    error({cli_executable_not_found, Name});
require_cli_executable(_Name, Path) ->
    Path.

finish_cli_vm(Port, Path) ->
    try
        %% Ask only this wrapper to kill its own child. Its existing timer is
        %% also a fallback; never launch a shell or kill an unrelated OS PID.
        case erlang:port_info(Port) of
            undefined -> ok;
            _ ->
                try port_command(Port, <<"stop\n">>)
                catch error:badarg -> ok %% Port exited between inspection/send.
                end
        end,
        confirm_cli_exit(Port, false, false,
                         erlang:monotonic_time(millisecond) + 5000, Path)
    after
        %% Closing a port alone is NOT proof that its OS child has exited.
        %% This releases the known port even when confirmation failed.
        try port_close(Port)
        catch error:badarg -> ok
        end
    end.

confirm_cli_exit(_Port, true, true, _Deadline, _Path) -> ok;
confirm_cli_exit(Port, ChildClosed, WrapperExited, Deadline, Path) ->
    Remaining = Deadline - erlang:monotonic_time(millisecond),
    %% A continuous stream of owned-port messages must not extend the bound.
    case Remaining =< 0 of
        true ->
            error({cli_termination_unconfirmed, Path, ChildClosed, WrapperExited});
        false -> confirm_cli_exit_event(Port, ChildClosed, WrapperExited,
                                        Deadline, Remaining, Path)
    end.

confirm_cli_exit_event(Port, ChildClosed, WrapperExited, Deadline, Remaining, Path) ->
    receive
        {Port, {data, {eol, <<"C">>}}} ->
            confirm_cli_exit(Port, true, WrapperExited, Deadline, Path);
        {Port, {exit_status, _}} ->
            confirm_cli_exit(Port, ChildClosed, true, Deadline, Path);
        {Port, {data, _}} ->
            confirm_cli_exit(Port, ChildClosed, WrapperExited, Deadline, Path)
    after Remaining ->
        error({cli_termination_unconfirmed, Path, ChildClosed, WrapperExited})
    end.

cli_vm_output(Port, Out, Err, Deadline) ->
    Remaining = Deadline - erlang:monotonic_time(millisecond),
    case Remaining =< 0 of
        true -> error(cli_vm_timeout);
        false -> cli_vm_output_event(Port, Out, Err, Deadline, Remaining)
    end.

cli_vm_output_event(Port, Out, Err, Deadline, Remaining) ->
    receive
        {Port, {data, {eol, <<"O", Data/binary>>}}} ->
            cli_vm_output(Port, [base64:decode(Data) | Out], Err, Deadline);
        {Port, {data, {eol, <<"E", Data/binary>>}}} ->
            cli_vm_output(Port, Out, [base64:decode(Data) | Err], Deadline);
        {Port, {data, {_, Data}}} when Data =/= <<"C">> ->
            %% Preserve launcher diagnostics, still waiting for actual OS exit.
            cli_vm_output(Port, Out, [Data | Err], Deadline);
        {Port, {exit_status, Status}} ->
            %% Retain the actual OS exit event for teardown's two-part proof.
            %% The child-close acknowledgement remains untouched in the mailbox.
            self() ! {Port, {exit_status, Status}},
            {Status, iolist_to_binary(lists:reverse(Out)),
             iolist_to_binary(lists:reverse(Err))}
    after Remaining ->
        error(cli_vm_timeout)
    end.

command(Arguments) ->
    Previous = application:get_env(dotes_entrypoint_test, arguments),
    ok = application:set_env(dotes_entrypoint_test, arguments, Arguments),
    {trap_exit, Trap} = process_info(self(), trap_exit),
    Reference = make_ref(),
    self() ! {unrelated_cli_message, Reference},
    {messages, Before} = process_info(self(), messages),
    OriginalLeader = group_leader(),
    try
        %% capture_output asserts the actual main result is nil, not a
        %% success-shaped substitute. Its recorder has a bounded reply wait.
        Output = store_test_ffi:capture_output(fun dotes:main/0),
        {trap_exit, Trap} = process_info(self(), trap_exit),
        {messages, Before} = process_info(self(), messages),
        OriginalLeader = group_leader(),
        %% No retry and no caller exit: main must release every real session
        %% before it returns, even for help and an empty list.
        {ok, Store} = open(),
        {ok, nil} = 'dotes@store':close(Store),
        {messages, Before} = process_info(self(), messages),
        Output
    after
        case Previous of
            {ok, Value} ->
                application:set_env(dotes_entrypoint_test, arguments, Value);
            undefined ->
                application:unset_env(dotes_entrypoint_test, arguments)
        end,
        %% Remove only this fixture's message, even when an assertion fails.
        receive {unrelated_cli_message, Reference} -> ok
        after 0 -> error(cli_consumed_unrelated_message)
        end
    end.

run(_DefaultDirectory, Start) ->
    {ok, Directory} = application:get_env(dotes_entrypoint_test, directory),
    'dotes@lifecycle':run(Directory, Start).

port(Builder, _DefaultPort) ->
    {ok, Port} = application:get_env(dotes_entrypoint_test, port),
    mist:port(Builder, Port).

start_web(Builder) ->
    Result = mist:start(Builder),
    case Result of
        {ok, {started, Pid, _}} -> started(Pid);
        {error, _} -> ok
    end,
    Result.

start_tui(Spec) ->
    Result = case application:get_env(dotes_entrypoint_test, mode) of
        {ok, tui_startup_exit} -> shore:start(Spec);
        {ok, tui_runtime_exit} ->
            %% Real Shore actor and redraw timer, with no OTP-28 raw terminal
            %% IO requirement. All rendering messages stay in the private
            %% lifecycle worker, which owns this real Subject.
            Renderer = 'gleam@erlang@process':new_subject(),
            'shore@internal':start_custom_renderer(Spec, {some, Renderer})
    end,
    case Result of
        {ok, Subject} ->
            {ok, Pid} = 'gleam@erlang@process':subject_owner(Subject),
            started(Pid);
        {error, _} -> ok
    end,
    Result.

columns() ->
    case application:get_env(dotes_entrypoint_test, mode) of
        {ok, tui_startup_exit} -> {error, enotsup};
        _ -> {ok, 80}
    end.

rows() -> {ok, 24}.

started(Pid) ->
    whereis(dotes_store_test_controller) ! {runtime_started, self(), Pid},
    ok.

exercise_main(Mode, Directory, Trap) ->
    Controller = self(),
    Reference = make_ref(),
    Caller = spawn(fun() ->
        process_flag(trap_exit, Trap),
        %% Preserve unrelated caller messages, including a genuine linked EXIT
        %% when the caller already traps. The helper must not reset its flag.
        Sentinel = spawn_link(fun() -> ok end),
        await_down(monitor(process, Sentinel), Sentinel),
        self() ! {unrelated, Reference},
        {messages, Before} = process_info(self(), messages),
        Output = store_test_ffi:capture_output(fun() ->
            case Mode of
                web_busy -> 'dotes@web':main();
                web_runtime_exit -> 'dotes@web':main();
                tui_startup_exit -> 'dotes@tui':main();
                tui_runtime_exit -> 'dotes@tui':main()
            end
        end),
        {trap_exit, Trap} = process_info(self(), trap_exit),
        {messages, Before} = process_info(self(), messages),
        %% Immediate, no retry: explicit cleanup must precede main's return.
        {ok, Store} = 'dotes@store':open_in(Directory),
        {ok, nil} = 'dotes@store':close(Store),
        Controller ! {Reference, completed, Output}
    end),
    Monitor = monitor(process, Caller),
    Linked = case Mode of
        web_runtime_exit -> kill_running_child();
        tui_runtime_exit -> kill_running_child();
        _ -> []
    end,
    Output = receive
        {Reference, completed, Captured} -> Captured;
        {'DOWN', Monitor, process, Caller, Reason} ->
            error({entrypoint_did_not_return, Mode, Trap, Reason})
    after 10000 -> error({entrypoint_timeout, Mode, Trap})
    end,
    await_down(Monitor, Caller),
    lists:foreach(fun(Pid) -> await_down(monitor(process, Pid), Pid) end, Linked),
    Expected = case Mode of
        web_busy -> <<"Cannot start the dotes web server">>;
        tui_startup_exit -> <<"Cannot start the dotes terminal">>;
        _ -> <<"The dotes application stopped unexpectedly.">>
    end,
    true = binary:match(Output, Expected) =/= nomatch,
    false = binary:match(Output, <<"Error closing store:">>) =/= nomatch,
    ok.

kill_running_child() ->
    receive
        {runtime_started, Worker, Child} ->
            await_monitor(Worker, Child, erlang:monotonic_time(millisecond) + 5000),
            {links, Linked} = process_info(Worker, links),
            exit(Child, kill),
            [Worker | Linked]
    after 5000 -> error(runtime_not_started)
    end.

await_monitor(Worker, Child, Deadline) ->
    {monitors, Monitors} = process_info(Worker, monitors),
    case lists:member({process, Child}, Monitors) of
        true -> ok;
        false ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true -> error(runtime_monitor_not_established);
                false -> receive after 1 -> await_monitor(Worker, Child, Deadline) end
            end
    end.

await_down(Monitor, Pid) ->
    receive {'DOWN', Monitor, process, Pid, _} -> ok
    after 5000 -> error({process_did_not_stop, Pid})
    end.
