-module(fold_short_circuit_test_ffi).
-export([
    count_ffi_fold_invocations/1, check_exception_preservation/1,
    check_fold_cleanup/2
]).

%% Gleam: fn check_fold_cleanup(table: table_type, run: fn() -> result) -> result
%% Run must leave this nonempty, writable table open, preserve its fixations,
%% and return normally (it may catch callback exceptions with the helper below).
%% Exercise the same Run directly and nested, with zero and two caller fixes.
check_fold_cleanup({_Type, TableReference, _KeyDecoder, _ValueDecoder}, Run) ->
    Name = slate_dets_ffi:table_name(TableReference),
    0 = caller_fixation_count(Name),
    Baseline = fixation_state(Name),
    Result = lists:foldl(fun(PriorFixes, _Previous) ->
        with_caller_fixations(Name, PriorFixes, fun() ->
            PriorFixes = caller_fixation_count(Name),
            FixedBaseline = fixation_state(Name),
            _ = Run(),
            FixedBaseline = fixation_state(Name),
            assert_can_insert(Name),
            %% Use a tagged accumulator so Run may itself return {error, _}
            %% without aborting the enclosing raw FFI traversal.
            OuterCallback = fun(_Entry, Acc) ->
                OuterCount = PriorFixes + 1,
                OuterCount = caller_fixation_count(Name),
                {_, true, true} = OuterBaseline = fixation_state(Name),
                case Acc of
                    not_run ->
                        Value = Run(),
                        OuterBaseline = fixation_state(Name),
                        assert_can_insert(Name),
                        {ran, Value};
                    {ran, _} -> Acc
                end
            end,
            {ok, {ran, LastResult}} =
                slate_dets_ffi:fold(TableReference, OuterCallback, not_run),
            FixedBaseline = fixation_state(Name),
            assert_can_insert(Name),
            LastResult
        end)
    end, nil, [0, 2]),
    Baseline = fixation_state(Name),
    Result.

with_caller_fixations(_Name, 0, Run) ->
    Run();
with_caller_fixations(Name, Count, Run) ->
    ok = dets:safe_fixtable(Name, true),
    try with_caller_fixations(Name, Count - 1, Run)
    after
        %% Release only this helper's acquisition, never drain leaked fixes.
        ok = dets:safe_fixtable(Name, false)
    end.

caller_fixation_count(Name) ->
    case dets:info(Name, safe_fixed) of
        false -> 0;
        {_Timestamp, Counters} ->
            case lists:keyfind(self(), 1, Counters) of
                false -> 0;
                {_Caller, Count} -> Count
            end
    end.

fixation_state(Name) ->
    Owner = dets:info(Name, owner),
    {links, CallerLinks} = process_info(self(), links),
    {links, TableLinks} = process_info(Owner, links),
    {dets:info(Name, safe_fixed),
        lists:member(Owner, CallerLinks), lists:member(self(), TableLinks)}.

assert_can_insert(Name) ->
    Object = {make_ref(), fold_cleanup_probe},
    try
        ok = dets:insert(Name, Object),
        [Object] = dets:lookup(Name, element(1, Object))
    after
        ok = dets:delete_object(Name, Object)
    end.

check_exception_preservation(Run) ->
    lists:foreach(fun(Class) ->
        Reason = {callback_failure, make_ref()},
        Stack = [{?MODULE, original_callback, 0, [{line, 123}]}],
        try Run(fun() -> erlang:raise(Class, Reason, Stack) end) of
            Returned -> error({callback_exception_swallowed, Returned})
        catch
            Class:Reason:ActualStack -> Stack = ActualStack;
            OtherClass:OtherReason:OtherStack ->
                error({callback_exception_changed, OtherClass, OtherReason, OtherStack})
        end
    end, [error, exit, throw]),
    nil.

count_ffi_fold_invocations(
    {_Type, TableReference, _KeyDecoder, _ValueDecoder} = Table
) ->
    check_fold_cleanup(Table, fun() ->
        Counter = make_ref(),
        put(Counter, 0),
        Callback = fun(_Entry, _Accumulator) ->
            put(Counter, get(Counter) + 1),
            {error, decode_error}
        end,
        try
            {ok, {error, decode_error}} =
                slate_dets_ffi:fold(TableReference, Callback, ok),
            1 = get(Counter)
        after
            erase(Counter)
        end
    end).
