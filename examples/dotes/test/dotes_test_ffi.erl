-module(dotes_test_ffi).
-export([socket_lifecycle/2, socket_init_failure/0, runtime_file_responses/0,
         guarded_requests/1]).

%% Gleam: fn guarded_requests(store: Store) -> String.
%% Borrow the store; return the observed fixture title ("one" in with_store).
%% Raw wire assertions are deliberately Erlang, as requested for this helper.
guarded_requests(Store) ->
    {ok, {note_listing, [{_, {note, Title, _, _}}], []}} =
        'dotes@store':list_notes(Store),
    true = is_binary(Title) andalso byte_size(Title) > 0,
    Parent = self(),
    Reference = make_ref(),
    {Owner, Monitor} = spawn_monitor(fun() ->
        receive {Reference, start} -> ok after 2000 -> error(start_timeout) end,
        Builder = mist:port(mist:bind(
            mist:new(fun(Request) -> 'dotes@web':handle_request(Request, Store) end),
            <<"127.0.0.1">>
        ), 0),
        Configured = mist:after_start(Builder, fun(Port, _, _) ->
            Parent ! {Reference, port, Port},
            nil
        end),
        {ok, {started, Server, _}} = mist:start(Configured),
        Parent ! {Reference, ready},
        receive
            {Reference, stop} -> gen_server:stop(Server, normal, 5000)
        after 30000 -> error(server_owner_timeout)
        end
    end),
    %% Trace only this private owner's descendants, never existing store/app
    %% processes. This also records components if an upgrade fails mid-init.
    try
        1 = erlang:trace(Owner, true, [procs, set_on_spawn]),
        Owner ! {Reference, start},
        Port = receive {Reference, port, Assigned} -> Assigned
        after 7000 -> error(listener_not_started)
        end,
        receive {Reference, ready} -> ok
        after 7000 -> error(listener_not_ready)
        end,
        lists:foreach(fun(Path) ->
            guarded_exchange(Port, Path, <<"evil.test:3000">>, none, false, Title)
        end, [<<"/">>, <<"/lustre/runtime.mjs">>, <<"/missing">>]),
        lists:foreach(fun(Origin) ->
            guarded_exchange(
                Port, <<"/ws">>, <<"localhost:3000">>, Origin, false, Title
            )
        end, [<<"http://evil.test">>, <<"null">>, none,
              <<"http://localhost:3001">>]),
        guarded_exchange(Port, <<"/ws">>, <<"evil.test:3000">>,
                         <<"http://localhost:3000">>, false, Title),
        lists:foreach(fun({Host, Origin}) ->
            guarded_exchange(Port, <<"/ws">>, Host, Origin, true, Title)
        end, [{<<"localhost:3000">>, <<"http://localhost:3000">>},
              {<<"127.0.0.1:3000">>, <<"http://127.0.0.1:3000">>}]),
        Title
    after
        Owner ! {Reference, stop},
        receive {'DOWN', Monitor, process, Owner, _} -> ok
        after 7000 -> ok
        end,
        try
            cleanup_guarded_processes([Owner], deadline(5000))
        after
            demonitor(Monitor, [flush]),
            receive {Reference, port, _} -> ok after 0 -> ok end,
            receive {Reference, ready} -> ok after 0 -> ok end
        end
    end.

guarded_exchange(Port, Path, Host, Origin, Allowed, Title) ->
    {ok, Client} = gen_tcp:connect({127,0,0,1}, Port,
        [binary, {active, false}, {packet, raw},
         {send_timeout, 2000}, {send_timeout_close, true}], 2000),
    try
        OriginHeader = case Origin of
            none -> [];
            _ -> [<<"Origin: ">>, Origin, <<"\r\n">>]
        end,
        Upgrade = case Path of
            <<"/ws">> ->
                [<<"Connection: Upgrade\r\nUpgrade: websocket\r\n">>,
                 <<"Sec-WebSocket-Version: 13\r\n">>,
                 <<"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n">>];
            _ -> []
        end,
        ok = gen_tcp:send(Client, [
            <<"GET ">>, Path, <<" HTTP/1.1\r\nHost: ">>, Host, <<"\r\n">>,
            OriginHeader, Upgrade, <<"\r\n">>
        ]),
        Deadline = deadline(3000),
        {Headers, Rest} = guarded_headers(Client, <<>>, Deadline),
        [Status | _] = binary:split(Headers, <<"\r\n">>, [global]),
        case Allowed of
            false ->
                <<"HTTP/1.1 403", _/binary>> = Status,
                {<<"Forbidden">>, <<>>} =
                    guarded_bytes(Client, Rest, 9, Deadline),
                %% No mount frame, including one coalesced with the HTTP reply.
                case gen_tcp:recv(Client, 0, 100) of
                    {error, timeout} -> ok;
                    {error, closed} -> ok;
                    Other -> error({unexpected_forbidden_data, Other})
                end;
            true ->
                <<"HTTP/1.1 101", _/binary>> = Status,
                Lower = string:lowercase(<<Headers/binary, "\r\n">>),
                {_, _} = binary:match(Lower, <<"upgrade: websocket\r\n">>),
                {_, _} = binary:match(Lower, <<"connection: upgrade\r\n">>),
                {_, _} = binary:match(Headers, <<"s3pPLMBiTxaQ9kYGzzhZRbK+xOo=">>),
                {Payload, Tail} = guarded_frame(Client, Rest, Deadline),
                %% Require Mount first. Async initial loading may put the note
                %% in a later Reconcile(kind: 1) patch, not the initial VDOM.
                %% json is part of the repository's supported OTP 27 stdlib.
                #{<<"kind">> := 0, <<"vdom">> := Vdom} = json:decode(Payload),
                case guarded_contains_title(Vdom, Title) of
                    true -> ok;
                    false -> guarded_patch_title(Client, Tail, Deadline, Title)
                end
        end
    after
        gen_tcp:close(Client)
    end.

guarded_patch_title(Client, Buffer, Deadline, Title) ->
    %% Check even when a whole frame is already buffered: repeated empty
    %% patches must not extend the original handshake/read deadline.
    _ = remaining(Deadline),
    {Payload, Rest} = guarded_frame(Client, Buffer, Deadline),
    %% Lustre 5.6 transport.reconcile_to_json encodes the changed VDOM under
    %% "patch"; inserted/replaced nodes and text changes carry the actual title.
    #{<<"kind">> := 1, <<"patch">> := Patch} = json:decode(Payload),
    true = is_map(Patch),
    case guarded_contains_title(Patch, Title) of
        true -> ok;
        false -> guarded_patch_title(Client, Rest, Deadline, Title)
    end.

guarded_contains_title(Title, Title) -> true;
guarded_contains_title(Map, Title) when is_map(Map) ->
    guarded_contains_title(maps:values(Map), Title);
guarded_contains_title(List, Title) when is_list(List) ->
    lists:any(fun(Value) -> guarded_contains_title(Value, Title) end, List);
guarded_contains_title(_, _) -> false.

guarded_headers(Client, Buffer, Deadline) ->
    case binary:split(Buffer, <<"\r\n\r\n">>) of
        [Headers, Rest] when byte_size(Headers) =< 16384 -> {Headers, Rest};
        [_] when byte_size(Buffer) < 16384 ->
            {ok, Data} = gen_tcp:recv(Client, 0, remaining(Deadline)),
            guarded_headers(Client, <<Buffer/binary, Data/binary>>, Deadline);
        _ -> error(response_headers_too_large)
    end.

%% Preserve bytes already read after the HTTP header or a WebSocket header.
guarded_bytes(_, Buffer, Count, _) when byte_size(Buffer) >= Count ->
    <<Value:Count/binary, Rest/binary>> = Buffer,
    {Value, Rest};
guarded_bytes(Client, Buffer, Count, Deadline) ->
    {ok, Data} = gen_tcp:recv(
        Client, Count - byte_size(Buffer), remaining(Deadline)
    ),
    guarded_bytes(Client, <<Buffer/binary, Data/binary>>, Count, Deadline).

guarded_frame(Client, Buffer, Deadline) ->
    %% No compression was offered: require a final, unmasked text frame.
    {<<16#81, 0:1, Short:7>>, Rest} =
        guarded_bytes(Client, Buffer, 2, Deadline),
    {Length, Data} = case Short of
        126 ->
            {<<N:16>>, Tail} = guarded_bytes(Client, Rest, 2, Deadline),
            {N, Tail};
        127 ->
            {<<N:64>>, Tail} = guarded_bytes(Client, Rest, 8, Deadline),
            {N, Tail};
        N -> {N, Rest}
    end,
    true = Length =< 1048576,
    guarded_bytes(Client, Data, Length, Deadline).

deadline(Milliseconds) ->
    erlang:monotonic_time(millisecond) + Milliseconds.

remaining(Deadline) ->
    case Deadline - erlang:monotonic_time(millisecond) of
        N when N > 0 -> N;
        _ -> error(guarded_request_timeout)
    end.

%% Mist 6.0.2 exposes start but no stop; its returned pid is an OTP supervisor.
%% Closing clients normally invokes on_close. Kill any surviving traced children
%% as a fallback (including a component whose WebSocket init/cleanup failed).
cleanup_guarded_processes(Known, Deadline) ->
    Barrier = erlang:trace_delivered(all),
    receive {trace_delivered, all, Barrier} -> ok
    after 1000 -> error(trace_delivery_timeout)
    end,
    Pids = guarded_spawned(Known),
    Alive = [Pid || Pid <- lists:usort(Pids), is_process_alive(Pid)],
    case Alive of
        [] -> ok;
        _ ->
            _ = remaining(Deadline),
            Monitors = [{Pid, monitor(process, Pid)} || Pid <- Alive],
            lists:foreach(fun(Pid) -> exit(Pid, kill) end, Alive),
            lists:foreach(fun({Pid, Ref}) ->
                try
                    receive {'DOWN', Ref, process, Pid, _} -> ok
                    after 1000 -> error({cleanup_timeout, Pid})
                    end
                after demonitor(Ref, [flush])
                end
            end, Monitors),
            cleanup_guarded_processes([], Deadline)
    end.

guarded_spawned(Pids) ->
    receive
        {trace, _, spawn, Child, _} -> guarded_spawned([Child | Pids]);
        {trace, _, _, _, _} -> guarded_spawned(Pids);
        {trace, _, _, _} -> guarded_spawned(Pids)
    after 0 -> Pids
    end.

%% Real loopback sockets exercise Mist's on_close contract, not just Next values.
socket_lifecycle(Store, FailSend) ->
    {Client, Server} = socket_pair(),
    Parent = self(),
    Reference = make_ref(),
    OnInit = fun(Connection) ->
        {ok, {State = {socket, Component, _}, _} = Initialised} =
            'dotes@web':init_socket(Store),
        {ok, ComponentPid} = 'gleam@erlang@process':subject_owner(Component),
        Parent ! {Reference, component, ComponentPid},
        case FailSend of
            true -> ok = gen_tcp:close(Server);
            false -> ok
        end,
        Initialised = 'dotes@web':finish_socket_init(Connection, {ok, Initialised}),
        Parent ! {Reference, state, State},
        Initialised
    end,
    OnClose = fun(State) ->
        'dotes@web':close_socket(State),
        Parent ! {Reference, closed},
        nil
    end,
    Handler = fun(State, {user, Message}, Connection) ->
        'dotes@web':loop_socket(State, {custom, Message}, Connection)
    end,
    try
        {ok, {started, WebsocketPid, _}} =
            'mist@internal@websocket':initialize_connection(
                OnInit, OnClose, Handler, Server, tcp, []
            ),
        ComponentPid = receive
            {Reference, component, Pid} -> Pid
        after 2000 -> error(component_not_started)
        end,
        SocketMonitor = monitor(process, WebsocketPid),
        ComponentMonitor = monitor(process, ComponentPid),
        receive {Reference, state, _} -> ok
        after 2000 -> error(socket_not_initialised)
        end,
        case FailSend of
            true -> ok;
            false ->
                ok = gen_tcp:controlling_process(Server, WebsocketPid),
                'mist@internal@websocket':set_active(tcp, Server),
                {ok, <<16#81, _/binary>>} = gen_tcp:recv(Client, 0, 2000),
                ok = gen_tcp:close(Client)
        end,
        receive {Reference, closed} -> ok
        after 2000 -> error(close_callback_not_called)
        end,
        await_down(SocketMonitor, WebsocketPid),
        await_down(ComponentMonitor, ComponentPid),
        false = is_process_alive(WebsocketPid),
        false = is_process_alive(ComponentPid),
        nil
    after
        gen_tcp:close(Client),
        gen_tcp:close(Server)
    end.

socket_init_failure() ->
    {Client, Server} = socket_pair(),
    PreviousTrap = process_flag(trap_exit, true),
    Parent = self(),
    Reference = make_ref(),
    OnInit = fun(Connection) ->
        Parent ! {Reference, initialising, self()},
        App = lustre:application(
            fun(_) ->
                Parent ! {Reference, component, self()},
                exit(normal)
            end,
            fun(Model, _) -> {Model, 'lustre@effect':none()} end,
            fun(_) -> 'lustre@element':none() end
        ),
        {error, _} = Started = lustre:start_server_component(App, nil),
        'dotes@web':finish_socket_init(Connection, Started)
    end,
    try
        {error, _} = 'mist@internal@websocket':initialize_connection(
            OnInit, fun(_) -> error(unexpected_close_callback) end,
            fun(_, _, _) -> error(unexpected_message) end,
            Server, tcp, []
        ),
        WebsocketPid = receive {Reference, initialising, Pid} -> Pid
        after 2000 -> error(init_not_called)
        end,
        await_down(monitor(process, WebsocketPid), WebsocketPid),
        ComponentPid = receive {Reference, component, Child} -> Child
        after 2000 -> error(component_not_initialised)
        end,
        await_down(monitor(process, ComponentPid), ComponentPid),
        receive {'EXIT', WebsocketPid, _} -> ok after 0 -> ok end,
        {error, closed} = gen_tcp:recv(Client, 0, 2000),
        false = is_process_alive(WebsocketPid),
        nil
    after
        process_flag(trap_exit, PreviousTrap),
        gen_tcp:close(Client),
        gen_tcp:close(Server)
    end.

runtime_file_responses() ->
    {response, 200, _, _} = 'dotes@web':serve_runtime(),
    %% This VM is private to the tests; restore its code path even on failure.
    Path = filename:join(code:lib_dir(lustre), "ebin"),
    true = code:del_path(Path),
    try
        {response, 500, _, _} = 'dotes@web':serve_runtime(),
        nil
    after
        true = code:add_patha(Path)
    end.

socket_pair() ->
    {ok, Listener} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127,0,0,1}}]),
    try
        {ok, {_, Port}} = inet:sockname(Listener),
        {ok, Client} = gen_tcp:connect({127,0,0,1}, Port, [binary, {active, false}]),
        {ok, Server} = gen_tcp:accept(Listener, 2000),
        {Client, Server}
    after
        gen_tcp:close(Listener)
    end.

await_down(Monitor, Pid) ->
    receive
        {'DOWN', Monitor, process, Pid, _} -> ok
    after 2000 -> error({process_still_running, Pid})
    end.
