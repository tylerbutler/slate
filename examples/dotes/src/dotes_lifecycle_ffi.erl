-module(dotes_lifecycle_ffi).
-export([with_cleanup/2, stop_owned_links/0, spawn_monitored/1, spawn_ordered/1]).

%% Only this module owns this fixed dictionary key. Retain at most one Pid,
%% never callbacks or Store handles. A dead tail is safe to monitor: noproc
%% means the predecessor has already finished. Owner exit removes the entry.
%% Option(Pid) is represented by none | {some, Pid}, not an unchecked cast.
-spec spawn_ordered(fun((none | {some, pid()}) -> nil)) -> nil.
spawn_ordered(Run) ->
    Key = {?MODULE, worker_tail},
    Previous = case get(Key) of
        undefined -> none;
        Pid when is_pid(Pid) -> {some, Pid}
    end,
    Worker = proc_lib:spawn_link(fun() -> Run(Previous) end),
    put(Key, Worker),
    nil.

%% proc_lib supplies the same diagnostics as gleam_erlang.process.spawn.
%% Installing the monitor atomically prevents a fast startup exit from being
%% mistaken for noproc. No link, trap flag, or unrelated caller message changes.
-spec spawn_monitored(fun(() -> nil)) -> {pid(), reference()}.
spawn_monitored(Run) ->
    proc_lib:spawn_opt(Run, [monitor]).

%% Exceptions keep their original class, reason and stack. Cleanup is not
%% detached: in particular, Store.close must reply before this process exits.
-spec with_cleanup(fun(() -> nil), fun(() -> nil)) -> nil.
with_cleanup(Run, Cleanup) ->
    try Run()
    after Cleanup()
    end.

%% Only the private, exit-trapping lifecycle process calls this function.
%% Its links belong to startup, never to the public caller. The store owner
%% is unlinked; neither it nor its quarantine guardians are force-stopped.
-spec stop_owned_links() -> nil.
stop_owned_links() ->
    {links, Links} = process_info(self(), links),
    Monitors = [{Pid, monitor(process, Pid)} || Pid <- Links, is_pid(Pid)],
    lists:foreach(fun({Pid, _}) -> exit(Pid, shutdown) end, Monitors),
    lists:foreach(fun({Pid, Ref}) ->
        receive {'DOWN', Ref, process, Pid, _} -> ok end
    end, Monitors),
    case Monitors of
        [] -> nil;
        %% Include links added while an earlier child was shutting down.
        _ -> stop_owned_links()
    end.
