-module(kanbeam_github).
-export([signature/3, webhook/2, repository/3, api/7, issue/2, issue_page/1, confirm_issue/3,
         push_changes/2, create_payload/2, issue_number/1, find_created/2, label_page/1,
         personal_enabled/0, set_up/5, authorize/3, personal_signature/4]).

signature(Secret, Body, Submitted) ->
    Expected = <<"sha256=", (binary:encode_hex(crypto:mac(hmac, sha256, Secret, Body), lowercase))/binary>>,
    byte_size(Secret) > 0 andalso byte_size(Submitted) =:= byte_size(Expected) andalso
        crypto:hash_equals(Expected, Submitted).

%% Keep issue text out of the webhook queue. Workers read the public API.
webhook(Event, Body) ->
    try event(Event, json:decode(Body))
    catch _:_ -> {error, nil}
    end.

event(<<"issues">>, #{<<"action">> := Action, <<"installation">> := #{<<"id">> := Installation},
                       <<"repository">> := #{<<"id">> := Repository},
                       <<"issue">> := #{<<"id">> := Issue, <<"number">> := Number} = Payload}) ->
    Accepted = [<<"opened">>, <<"edited">>, <<"closed">>, <<"reopened">>, <<"labeled">>,
                <<"unlabeled">>, <<"assigned">>, <<"unassigned">>],
    case lists:member(Action, Accepted) andalso not maps:is_key(<<"pull_request">>, Payload) of
        false -> {error, nil};
        true ->
            Timestamp = maps:get(<<"updated_at">>, Payload, null),
            Version = case issue_timestamp(Timestamp) of
                {ok, Seconds} -> #{<<"issue_updated_at">> => Seconds};
                error -> #{}
            end,
            Extra = case Action of
                <<"opened">> -> Version#{<<"opened">> => true};
                <<"reopened">> -> Version#{<<"reopened_at">> => Timestamp};
                _ -> Version
            end,
            delivery(<<"issue">>, Installation, Repository, Number, Issue, Extra)
    end;
event(<<"label">>, #{<<"installation">> := #{<<"id">> := Installation},
                    <<"repository">> := #{<<"id">> := Repository}, <<"label">> := #{<<"id">> := Id}}) ->
    delivery(<<"label">>, Installation, Repository, 0, Id, #{});
event(Event, #{<<"installation">> := #{<<"id">> := Installation}} = Payload)
        when Event =:= <<"installation">>; Event =:= <<"installation_repositories">>;
             Event =:= <<"repository">> ->
    Repository = case Event of
        <<"repository">> -> maps:get(<<"id">>, maps:get(<<"repository">>, Payload));
        _ -> 0
    end,
    delivery(<<"access">>, Installation, Repository, 0, 0, #{});
event(_, _) -> {error, nil}.

delivery(Kind, Installation, Repository, Number, Issue, Extra)
        when is_integer(Installation), Installation > 0, is_integer(Repository), Repository >= 0,
             is_integer(Number), Number >= 0, is_integer(Issue), Issue >= 0 ->
    {ok, {Kind, Installation, Repository, Number, Issue, json_text(Extra)}};
delivery(_, _, _, _, _, _) -> {error, nil}.

repository(Installation, Repository, Credential) ->
    case token(Installation, Repository, Credential) of
        {ok, Token} ->
            Path = <<"/repositories/", (integer_to_binary(Repository))/binary>>,
            case request(get, Path, Token, <<>>) of
                {ok, {Body, _}} -> validate_repository(Body, Repository);
                {error, {Code, _}} = Error when Code =:= 401; Code =:= 404 ->
                    forget_token(Installation, Repository, Credential),
                    Error;
                Error -> Error
            end;
        Error -> Error
    end.

validate_repository(Body, Repository) ->
    try json:decode(Body) of
        #{<<"id">> := Repository, <<"private">> := false, <<"visibility">> := <<"public">>,
          <<"has_issues">> := true, <<"full_name">> := Name} ->
            case valid_name(Name) of
                true -> {ok, Name};
                false -> {error, {422, 0}}
            end;
        _ -> {error, {451, 0}}
    catch _:_ -> {error, {502, 0}}
    end.

api(Method, Installation, Repository, Credential, Name, Endpoint, Body) ->
    case valid_name(Name) of
        false -> {error, {422, 0}};
        true ->
            %% Read issue data through a public-only request. A repository can become
            %% private after the installation preflight and before the content request.
            Auth = case Method of <<"GET">> -> {ok, <<>>}; _ -> token(Installation, Repository, Credential) end,
            case Auth of
                {ok, Token} ->
                    Path = case Method of
                        <<"GET">> -> <<"/repositories/", (integer_to_binary(Repository))/binary, Endpoint/binary>>;
                        _ -> <<"/repos/", Name/binary, Endpoint/binary>>
                    end,
                    pause_mutations(Method),
                    case request(method(Method), Path, Token, Body) of
                        {error, {401, _}} = Error ->
                            forget_token(Installation, Repository, Credential),
                            Error;
                        Result -> Result
                    end;
                Error -> Error
            end
    end.

pause_mutations(<<"GET">>) -> ok;
pause_mutations(_) ->
    Now = erlang:monotonic_time(millisecond),
    case get(github_last_mutation) of
        Last when is_integer(Last), Now - Last < 1000 -> timer:sleep(1000 - (Now - Last));
        _ -> ok
    end,
    put(github_last_mutation, erlang:monotonic_time(millisecond)).

valid_name(Name) ->
    re:run(Name, <<"\\A[A-Za-z0-9-]+/[A-Za-z0-9_.-]+\\z">>, [{capture, none}]) =:= match
        andalso not lists:member(lists:last(binary:split(Name, <<"/">>)), [<<".">>, <<"..">>]).

method(<<"GET">>) -> get;
method(<<"PATCH">>) -> patch;
method(<<"POST">>) -> post.

token(Installation, Repository, Credential) ->
    Key = token_key(Installation, Repository, Credential),
    Cache = token_cache(),
    Now = erlang:system_time(second),
    case ets:lookup(Cache, Key) of
        [{Key, Token, Expiry}] when Expiry > Now -> {ok, Token};
        _ ->
            case installation_token(Installation, Repository, Credential) of
                {ok, Token} ->
                    ets:select_delete(Cache, [{{'_', '_', '$1'}, [{'=<', '$1', Now}], [true]}]),
                    case ets:info(Cache, size) >= 128 of
                        true -> ets:delete_all_objects(Cache);
                        false -> ok
                    end,
                    ets:insert(Cache, {Key, Token, Now + 3300}),
                    {ok, Token};
                Error -> Error
            end
    end.

token_cache() ->
    %% Crash reports can include the process dictionary. Keep only the table identifier there.
    case get(github_token_table) of
        undefined ->
            Cache = ets:new(github_token_cache, [set, private]),
            put(github_token_table, Cache),
            Cache;
        Cache -> Cache
    end.

token_key(Installation, Repository, Credential) ->
    {Installation, Repository, crypto:hash(sha256, Credential)}.

forget_token(Installation, Repository, Credential) ->
    ets:delete(token_cache(), token_key(Installation, Repository, Credential)).

installation_token(Installation, Repository, Credential) ->
    case app_jwt(Installation, Credential) of
        {ok, JWT} ->
            Path = <<"/app/installations/", (integer_to_binary(Installation))/binary, "/access_tokens">>,
            Body = json_text(#{<<"repository_ids">> => [Repository],
                <<"permissions">> => #{<<"issues">> => <<"write">>}}),
            case request(post, Path, JWT, Body) of
                {ok, {Reply, _}} ->
                    try json:decode(Reply) of
                        #{<<"token">> := Token, <<"permissions">> := #{<<"issues">> := <<"write">>}}
                            when is_binary(Token) -> {ok, Token};
                        #{<<"token">> := Token} when is_binary(Token), Credential =:= <<>> -> {ok, Token};
                        #{<<"token">> := _} -> {error, {422, 0}};
                        _ -> {error, {502, 0}}
                    catch _:_ -> {error, {502, 0}} end;
                Error -> Error
            end;
        Error -> Error
    end.

personal_enabled() ->
    encryption_key() =/= error.

encryption_key() ->
    try binary:decode_hex(list_to_binary(os:getenv("GITHUB_CREDENTIALS_KEY"))) of
        <<Key:32/binary>> -> {ok, Key};
        _ -> error
    catch _:_ -> error
    end.

set_up(App, Installation, Pem, Secret, Name) ->
    case encryption_key() of
        error -> {error, {503, 0}};
        {ok, Key} ->
            try
                match = re:run(App, <<"\\A[1-9][0-9]{0,18}\\z">>, [{capture, none}]),
                true = Installation > 0 andalso Installation =< 9223372036854775807,
                true = byte_size(Pem) =< 16384,
                true = byte_size(Secret) >= 32 andalso byte_size(Secret) =< 256,
                _ = private_key(Pem),
                Nonce = crypto:strong_rand_bytes(12),
                Plain = json_text(#{app => App, pem => Pem, secret => Secret}),
                {Encrypted, Tag} = crypto:crypto_one_time_aead(aes_256_gcm, Key, Nonce, Plain,
                    associated_data(Installation), 16, true),
                Credential = base64:encode(<<Nonce/binary, Tag/binary, Encrypted/binary>>),
                case authorize(Installation, Credential, Name) of
                    {ok, {Id, Canonical}} -> {ok, {Id, Canonical, Credential}};
                    Error -> Error
                end
            catch _:_ -> {error, {422, 0}}
            end
    end.

authorize(Installation, Credential, Name) ->
    case byte_size(Name) =< 201 andalso valid_name(Name) of
        false -> {error, {422, 0}};
        true ->
            case request(get, <<"/repos/", Name/binary>>, <<>>, <<>>) of
                {ok, {Body, _}} -> authorize_repository(Body, Installation, Credential);
                Error -> Error
            end
    end.

authorize_repository(Body, Installation, Credential) ->
    try json:decode(Body) of
        #{<<"id">> := Id, <<"visibility">> := <<"public">>, <<"private">> := false,
          <<"has_issues">> := true} when is_integer(Id), Id > 0 ->
            case repository(Installation, Id, Credential) of
                {ok, Canonical} -> {ok, {Id, Canonical}};
                Error -> Error
            end;
        _ -> {error, {451, 0}}
    catch _:_ -> {error, {502, 0}}
    end.

associated_data(Installation) -> <<"kanbeam-github-v1:", (integer_to_binary(Installation))/binary>>.

open_credential(Installation, Credential) ->
    {ok, Key} = encryption_key(),
    <<Nonce:12/binary, Tag:16/binary, Encrypted/binary>> = base64:decode(Credential),
    json:decode(crypto:crypto_one_time_aead(aes_256_gcm, Key, Nonce, Encrypted,
        associated_data(Installation), Tag, false)).

personal_signature(Installation, Credential, Raw, Submitted) ->
    try open_credential(Installation, Credential) of
        #{<<"secret">> := Secret} -> {ok, signature(Secret, Raw, Submitted)}
    catch _:_ -> {error, nil}
    end.

private_key(Pem) ->
    [Entry] = public_key:pem_decode(Pem),
    Key = public_key:pem_entry_decode(Entry),
    'RSAPrivateKey' = element(1, Key),
    Key.

app_credentials(_, <<>>) ->
    App = list_to_binary(os:getenv("GITHUB_APP_ID")),
    {ok, Pem} = file:read_file(os:getenv("GITHUB_APP_KEY_FILE")),
    {App, Pem};
app_credentials(Installation, Credential) ->
    #{<<"app">> := App, <<"pem">> := Pem} = open_credential(Installation, Credential),
    {App, Pem}.

app_jwt(Installation, Credential) ->
    try
        {App, Pem} = app_credentials(Installation, Credential),
        match = re:run(App, <<"\\A[0-9]+\\z">>, [{capture, none}]),
        Key = private_key(Pem),
        Now = erlang:system_time(second),
        Claims = json_text(#{<<"iss">> => App, <<"iat">> => Now - 60, <<"exp">> => Now + 8 * 60}),
        Header = url64(<<"{\"alg\":\"RS256\",\"typ\":\"JWT\"}">>),
        Signed = <<Header/binary, ".", (url64(Claims))/binary>>,
        Joint = <<Signed/binary, ".", (url64(public_key:sign(Signed, sha256, Key)))/binary>>,
        {ok, Joint}
    catch _:_ -> {error, {503, 0}}
    end.

url64(Bits) -> base64:encode(Bits, #{mode => urlsafe, padding => false}).
json_text(Value) -> iolist_to_binary(json:encode(Value)).

request(Method, Path, Token, Body) ->
    try
        {ok, _} = application:ensure_all_started(inets),
        {ok, _} = application:ensure_all_started(ssl),
        Common = [{"accept", "application/vnd.github+json"}, {"user-agent", "Kanbeam-GitHub-App"},
            {"x-github-api-version", "2026-03-10"}],
        Auth = case Token of <<>> -> Common; _ -> [{"authorization", "Bearer " ++ binary_to_list(Token)} | Common] end,
        Headers = case Method of get -> [{"cache-control", "no-cache"} | Auth]; _ -> Auth end,
        Url = "https://api.github.com" ++ binary_to_list(Path),
        Payload = case Method of get -> {Url, Headers}; _ -> {Url, Headers, "application/json", Body} end,
        SSL = [{verify, verify_peer},{cacerts, public_key:cacerts_get()},
               {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}],
        case httpc:request(Method, Payload,
            [{ssl, SSL}, {autoredirect, false}, {connect_timeout, 5000}, {timeout, 12000}],
            [{body_format, binary}]) of
            {ok, {{_, Code, _}, ReplyHeaders, Reply}} when Code >= 200, Code < 300 ->
                Link = proplists:get_value("link", ReplyHeaders, ""),
                {ok, {Reply, string:find(Link, "rel=\"next\"") =/= nomatch}};
            {ok, {{_, Code, _}, ReplyHeaders, Reply}} ->
                {error, {Code, retry_seconds(Code, ReplyHeaders, Reply)}};
            _ -> {error, {503, 0}}
        end
    catch _:_ -> {error, {503, 0}}
    end.

retry_seconds(Code, Headers, Reply) ->
    Retry = integer_header("retry-after", Headers),
    Reset = case proplists:get_value("x-ratelimit-remaining", Headers) of
        "0" -> integer_header("x-ratelimit-reset", Headers) - erlang:system_time(second) + 1;
        _ -> 0
    end,
    case Code of
        429 -> max(60, max(Reset, Retry));
        403 ->
            Secondary = case binary:match(Reply, <<"secondary rate limit">>) of
                nomatch -> 0;
                _ -> 60
            end,
            max(Secondary, max(Reset, Retry));
        _ -> max(0, max(Reset, Retry))
    end.

integer_header(Key, Headers) ->
    case string:to_integer(proplists:get_value(Key, Headers, "")) of
        {N, ""} -> N;
        _ -> 0
    end.

issue_timestamp(Timestamp) when is_binary(Timestamp) ->
    try {ok, calendar:rfc3339_to_system_time(binary_to_list(Timestamp))}
    catch _:_ -> error
    end;
issue_timestamp(_) -> error.

issue(Body, Minimum) ->
    try normalize_issue(json:decode(Body)) of
        skip -> {error, 404};
        Value when Minimum =:= 0 -> {ok, json_text(Value)};
        #{<<"updated_at">> := Updated} = Value ->
            case issue_timestamp(Updated) of
                {ok, Seconds} when Seconds >= Minimum -> {ok, json_text(Value)};
                {ok, _} -> {error, 425};
                error -> {error, 502}
            end
    catch _:_ -> {error, 404}
    end.

confirm_issue(Body, Written, Id) ->
    try
        #{<<"id">> := Id, <<"updated_at">> := Version, <<"labels">> := WrittenLabels} = json:decode(Written),
        {ok, Minimum} = issue_timestamp(Version),
        case issue(Body, Minimum) of
            {ok, Public} ->
                case json:decode(Public) of
                    #{<<"id">> := Id, <<"updated_at">> := Updated, <<"labels">> := PublicLabels} ->
                        case issue_timestamp(Updated) of
                            {ok, Minimum} ->
                                case label_ids(PublicLabels) =:= label_ids(WrittenLabels) of
                                    true -> {ok, Public};
                                    false -> {error, 425}
                                end;
                            {ok, _} -> {ok, Public}
                        end;
                    _ -> {error, 409}
                end;
            Error -> Error
        end
    catch _:_ -> {error, 502}
    end.

label_ids(Labels) -> lists:sort([Id || #{<<"id">> := Id} <- Labels]).

issue_page(Body) ->
    try
        Values = [Value || Raw <- json:decode(Body), Value <- [normalize_issue(Raw)], Value =/= skip],
        {ok, lists:map(fun json_text/1, Values)}
    catch _:_ -> {error, nil}
    end.

normalize_issue(#{<<"pull_request">> := _}) -> skip;
normalize_issue(#{<<"id">> := Id, <<"number">> := Number, <<"title">> := Title,
                  <<"state">> := State, <<"updated_at">> := Updated, <<"created_at">> := Created} = Raw)
        when is_integer(Id), Id > 0, is_integer(Number), Number > 0,
             is_binary(Title), is_binary(Updated), is_binary(Created),
             State =:= <<"open">> orelse State =:= <<"closed">> ->
    {Text, Marker} = issue_body(maps:get(<<"body">>, Raw, <<>>)),
    #{
        <<"id">> => Id, <<"number">> => Number, <<"title">> => clean(Title, 200),
        <<"body">> => clean(Text, 8000), <<"marker">> => Marker, <<"state">> => State,
        <<"updated_at">> => Updated, <<"created_at">> => Created, <<"closed_at">> => maps:get(<<"closed_at">>,Raw,null),
        <<"assignees">> => [A || #{<<"id">> := A} <- maps:get(<<"assignees">>, Raw, []), is_integer(A), A > 0],
        <<"labels">> => labels(maps:get(<<"labels">>, Raw, []))
    };
normalize_issue(_) -> skip.

issue_body(<<"<!-- kanbeam:", Id:36/binary, " -->\n\n", Text/binary>>) ->
    case re:run(Id, <<"^[0-9a-f-]{36}$">>, [{capture, none}]) of
        match -> {Text,Id};
        _ -> {Text,null}
    end;
issue_body(Text) -> {Text,null}.

clean(Value, Max) when is_binary(Value) ->
    Chars = unicode:characters_to_list(Value),
    unicode:characters_to_binary(lists:sublist([C || C <- Chars, C =:= 9 orelse C =:= 10 orelse C >= 32], Max));
clean(_, _) -> <<>>.

labels(Values) ->
    [#{<<"id">> => Id, <<"name">> => clean(Name, 50), <<"color">> => Color,
       <<"description">> => clean(maps:get(<<"description">>, Label, <<>>), 255)}
     || #{<<"id">> := Id, <<"name">> := Name, <<"color">> := Color} = Label <- Values,
        is_integer(Id), is_binary(Name), is_binary(Color)].

label_page(Body) ->
    try {ok, [{maps:get(<<"id">>, Label),json_text(Label)} || Label <- labels(json:decode(Body))]}
    catch _:_ -> {error, nil} end.

issue_number(Body) ->
    try json:decode(Body) of
        #{<<"number">> := Number} when is_integer(Number), Number > 0 -> {ok, Number};
        _ -> {error, nil}
    catch _:_ -> {error, nil} end.

find_created(Body, Marker) ->
    try
        Numbers = [Number || #{<<"body">> := Text, <<"number">> := Number} = Raw <- json:decode(Body),
            not maps:is_key(<<"pull_request">>,Raw), element(2,issue_body(Text)) =:= Marker],
        case Numbers of [Number] -> {ok, Number}; _ -> {error, nil} end
    catch _:_ -> {error, nil} end.

push_changes(Context, Live) ->
    try
        #{<<"desired">> := DesiredRaw, <<"baseline">> := BaselineRaw, <<"labels">> := LocalLabels} = json:decode(Context),
        Desired = maps:remove(<<"labels">>, DesiredRaw),
        Baseline = maps:remove(<<"labels">>, BaselineRaw),
        Remote = json:decode(Live),
        Current = maps:with(maps:keys(Desired), Remote),
        Conflict = Current =/= Desired andalso Current =/= Baseline,
        Fields = case Conflict of
            true -> #{};
            false -> maps:filter(fun(K,V) -> maps:get(K, Current, null) =/= V end, Desired)
        end,
        {Changes, ToCreate} = merge_labels(DesiredRaw, BaselineRaw, Remote, LocalLabels, Fields),
        case {map_size(Changes), Conflict} of
            {0, false} -> {ok, {<<"same">>, <<>>, []}};
            {0, true} -> {ok, {<<"conflict">>, <<>>, []}};
            _ ->
                Patch = case {maps:find(<<"body">>,Changes),maps:get(<<"marker">>,Remote,null)} of
                    {{ok,Text},Marker} when is_binary(Marker) -> Changes#{<<"body">> => marked(Text,Marker)};
                    _ -> Changes
                end,
                Mode = case Conflict of true -> <<"merge">>; false -> <<"push">> end,
                {ok, {Mode, json_text(Patch), ToCreate}}
        end
    catch _:_ -> {error, nil}
    end.

merge_labels(#{<<"labels">> := Desired}, Baseline, Remote, LocalLabels, Fields) ->
    Wanted = label_set(Desired),
    Before = label_set(maps:get(<<"labels">>, Baseline, [])),
    Live = label_set([Name || #{<<"name">> := Name} <- maps:get(<<"labels">>, Remote)]),
    Added = maps:without(maps:keys(Before), Wanted),
    Removed = maps:without(maps:keys(Wanted), Before),
    Final = maps:merge(Added, maps:without(maps:keys(Removed), Live)),
    case Final =:= Live of
        true -> {Fields, []};
        false ->
            Missing = maps:without(maps:keys(Live), Added),
            ToCreate = [{Name,json_text(L)} || #{<<"name">> := Name} = L <- LocalLabels,
                maps:is_key(label_key(Name), Missing)],
            {Fields#{<<"labels">> => lists:sort(maps:values(Final))}, ToCreate}
    end;
merge_labels(_, _, _, _, Fields) -> {Fields, []}.

label_set(Names) -> maps:from_list([{label_key(Name), Name} || Name <- Names]).

label_key(Name) -> string:lowercase(unicode:characters_to_nfc_list(Name)).

create_payload(Context, Marker) ->
    #{<<"title">> := Title, <<"body">> := Body} = json:decode(Context),
    json_text(#{<<"title">> => Title, <<"body">> => marked(Body,Marker)}).

marked(Text, Marker) -> <<"<!-- kanbeam:", Marker/binary, " -->\n\n", Text/binary>>.
