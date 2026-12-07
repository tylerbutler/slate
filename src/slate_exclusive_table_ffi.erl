-module(slate_exclusive_table_ffi).
-export([table_filename/1, table_pid/1, still_open/2, lock_error_detail/1,
         exit_detail/1, log_guardian_stopped/2, log_owner_cleanup/3,
         log_undelivered/3, log_exception_cleanup/3, capture_path/1,
         capture_volume_path/2, exception_error/1, validate_filename/1]).

%% Call after cwd capture, before spawning the guardian or loading native code.
%% Native locking uses UTF-8 bytes, but DETS receives Unicode character lists.
%% On Unix +fnl those lists are encoded as Latin-1, naming a different file.
%% Reject even ASCII: a symlink can resolve to a non-ASCII canonical target.
%% gleam_erlang has no typed API for the VM's native filename encoding.
validate_filename(Path) when is_binary(Path) ->
    case {os:type(), file:native_name_encoding()} of
        {{unix, _}, latin1} ->
            {error, {unsupported_platform,
                     <<"Exclusive sessions require UTF-8 native filename encoding "
                       "on Unix; native filename encoding is latin1 (+fnl).">>}};
        _ -> {ok, Path}
    end.

%% Capture the invocation directory, not the native lock's canonical identity.
%% filepath requires Unicode and has no cwd capture API. filename:absname/2
%% normalizes separators/dot components and loses UNC roots for root-relative
%% input, so Windows volume anchoring below uses explicit binary segments.
%% Never decode or normalize the supplied binary: link/../file must still walk
%% the link before walking its parent. Native acquisition validates the target.
capture_path(Path) when is_binary(Path) ->
    case filename:pathtype(Path) of
        absolute -> {ok, Path};
        Type ->
            case file:get_cwd() of
                {ok, Cwd} -> capture_relative(Type, Path, cwd_binary(Cwd));
                {error, Reason} -> cwd_error(Path, Reason)
            end
    end.

capture_relative(relative, Path, Cwd) ->
    {ok, anchor(Cwd, Path, element(1, os:type()) =:= win32)};
capture_relative(volumerelative, Path, Cwd) ->
    capture_volume_path(Path, Cwd).

%% Internal Erlang interface, not a public Gleam API. The caller has classified
%% Path as Windows volume-relative. Root parsing is independent of os:type(),
%% allowing the same production branch to be exercised on every test host.
%% Unsupported device namespaces fail closed; the input suffix is never parsed.
capture_volume_path(Path, Cwd) when is_binary(Path), is_binary(Cwd) ->
    case windows_root(Cwd) of
        {ok, Root} -> capture_volume_relative(Path, Cwd, Root);
        error -> cwd_error(Path, {unsupported_windows_cwd, Cwd})
    end.

capture_volume_relative(<<Drive, $:, Rest/binary>> = Path, Cwd, _Root)
  when (Drive >= $A andalso Drive =< $Z) orelse
       (Drive >= $a andalso Drive =< $z) ->
    %% A drive-relative name uses that drive's cwd, not necessarily the VM's
    %% current drive. Reuse the captured cwd on the same drive. Unlike OTP's
    %% absname fallback, a failed drive cwd lookup is an explicit OS failure.
    case Cwd of
        <<Current, $:, _/binary>> when (Current bor 32) =:= (Drive bor 32) ->
            {ok, anchor(Cwd, Rest, true)};
        _ ->
            case file:get_cwd([Drive, $:]) of
                {ok, DriveCwd} ->
                    Binary = cwd_binary(DriveCwd),
                    case windows_root(Binary) of
                        {ok, _} -> {ok, anchor(Binary, Rest, true)};
                        error -> cwd_error(Path, {unsupported_windows_cwd, Binary})
                    end;
                {error, Reason} -> cwd_error(Path, Reason)
            end
    end;
capture_volume_relative(<<Sep, Suffix/binary>>, _Cwd, Root)
  when Sep =:= $/; Sep =:= $\\ ->
    {ok, <<Root/binary, Suffix/binary>>}.

windows_root(Cwd) ->
    %% Normalize only the captured prefix for root recognition, never Path.
    Normal = binary:replace(Cwd, <<"\\">>, <<"/">>, [global]),
    case Normal of
        <<"//?/", _/binary>> -> error;
        <<"//./", _/binary>> -> error;
        <<"/??/", _/binary>> -> error;
        <<"//??/", _/binary>> -> error;
        <<Drive, $:, $/, _/binary>>
          when (Drive >= $A andalso Drive =< $Z) orelse
               (Drive >= $a andalso Drive =< $z) ->
            {ok, <<Drive, $:, $/>>};
        <<"//", Rest/binary>> ->
            case binary:split(Rest, <<"/">>, [global]) of
                [Server, Share | _] when Server =/= <<>>, Share =/= <<>>,
                                         Server =/= <<".">>, Server =/= <<"..">>,
                                         Share =/= <<".">>, Share =/= <<"..">> ->
                    {ok, <<"//", Server/binary, $/, Share/binary, $/>>};
                _ -> error
            end;
        _ -> error
    end.

anchor(Cwd, Path, Windows) ->
    case binary:last(Cwd) of
        $/ -> <<Cwd/binary, Path/binary>>;
        $\\ when Windows =:= true -> <<Cwd/binary, Path/binary>>;
        _ -> <<Cwd/binary, $/, Path/binary>>
    end.

cwd_binary(Cwd) when is_binary(Cwd) -> Cwd;
cwd_binary(Cwd) ->
    %% Match OTP's filename encoding for the prefix only, including +fnu/+fnl.
    case unicode:characters_to_binary(Cwd, unicode, file:native_name_encoding()) of
        Binary when is_binary(Binary) -> Binary;
        Other -> error({exclusive_cwd_encoding_invalid, Other})
    end.

cwd_error(Path, Reason) ->
    {error, {os_failure, {file_error_context, {some, Path}, detail(Reason)}}}.

%% DETS has no typed Gleam inspection API. Keep filename encoding and tagged
%% handle inspection at this boundary; ownership and ordering live in Gleam.
table_filename(Table) ->
    try dets:info(Table, filename) of
        undefined -> inspection_error({exclusive_table_filename_unavailable, Table});
        Filename -> filename_text(Filename)
    catch
        error:badarg -> inspection_error({exclusive_table_filename_unavailable, Table})
    end.

filename_text(Filename) ->
    %% A charlist follows the VM's filename encoding, not necessarily UTF-8.
    %% Under +fnl, interpreting byte 255 as Unicode U+00FF changes identity.
    try native_filename(Filename) of
        Binary when is_binary(Binary) -> validate_filename_text(Binary);
        Other -> inspection_error({exclusive_table_filename_invalid, Other})
    catch
        error:badarg -> inspection_error({exclusive_table_filename_invalid, Filename})
    end.

native_filename(Filename) when is_binary(Filename) -> Filename;
native_filename(Filename) ->
    unicode:characters_to_binary(Filename, unicode, file:native_name_encoding()).

validate_filename_text(Binary) ->
    case unicode:characters_to_binary(Binary) of
        Text when is_binary(Text) -> {ok, Text};
        Other -> inspection_error({exclusive_table_filename_invalid, Other})
    end.

table_pid(Table) ->
    try dets:info(slate_dets_ffi:table_name(Table), pid) of
        Pid when is_pid(Pid) -> {ok, Pid};
        Other -> inspection_error({exclusive_table_pid_unavailable, Other})
    catch
        error:badarg -> inspection_error({exclusive_table_pid_unavailable, Table})
    end.

exception_error({Class, Reason}) ->
    {unexpected_error, detail({exclusive_session_exception, Class, Reason})}.

inspection_error(Reason) -> {error, {unexpected_error, detail(Reason)}}.

still_open(Table, Pid) ->
    dets:info(slate_dets_ffi:table_name(Table), pid) =:= Pid.

lock_error_detail(Error) -> detail(Error).

exit_detail(Reason) -> detail(raw_exit(Reason)).

raw_exit(normal) -> normal;
raw_exit(killed) -> killed;
raw_exit({abnormal, Reason}) -> Reason.

log_guardian_stopped(Path, Reason) ->
    logger:error(#{event => slate_exclusive_guardian_stopped,
                   path => Path, reason => raw_exit(Reason)}),
    nil.

log_owner_cleanup(Path, Failures, Reason) ->
    logger:error(#{event => slate_exclusive_cleanup_failed,
                   path => Path, owner_exit => raw_exit(Reason), failures => Failures}),
    nil.

log_undelivered(Path, Error, Reason) ->
    logger:error(#{event => slate_exclusive_cleanup_failed,
                   path => Path, owner_exit => raw_exit(Reason), error => Error}),
    nil.

log_exception_cleanup(Path, Error, {Class, Reason}) ->
    logger:error(#{event => slate_exclusive_cleanup_failed,
                   path => Path, exception_class => Class, exception_reason => Reason,
                   error => Error}),
    nil.

detail(Reason) -> unicode:characters_to_binary(io_lib:format("~tp", [Reason])).
