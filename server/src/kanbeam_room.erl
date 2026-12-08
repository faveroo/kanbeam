-module(kanbeam_room).
-behaviour(gen_server).
-export([start_link/1, run/2, join/2, changed/1, init/1, handle_call/3, handle_cast/2, handle_info/2]).
-define(IDLE, 60000).

start_link(Board) ->
    gen_server:start_link({global, {?MODULE, Board}}, ?MODULE, [], []).

run(Board, Command) -> call(Board, {run, Command}).
join(Board, User) -> call(Board, {join, self(), User}).

changed(Board) ->
    case global:whereis_name({?MODULE, Board}) of
        undefined -> nil;
        Pid ->
            case process_info(Pid, message_queue_len) of
                {message_queue_len, N} when N < 64 -> gen_server:cast(Pid, changed);
                _ -> ok
            end,
            nil
    end.

call(Board, Message) ->
    try
        {ok, Pid} = kanbeam_room_sup:room(Board),
        case process_info(Pid, message_queue_len) of
            {message_queue_len, N} when N < 64 ->
                gen_server:call(Pid, {erlang:monotonic_time(millisecond)+5000, Message}, 10000);
            _ -> {error, limited}
        end
    catch exit:_ -> {error, unavailable}; error:_ -> {error, unavailable}
    end.

%% PostgreSQL owns board state. Only live socket monitors reside here.
init([]) -> {ok, #{}, ?IDLE}.

handle_call({Deadline, Message}, _From, Members) ->
    case erlang:monotonic_time(millisecond) > Deadline of
        true -> {reply, {error, limited}, Members, ?IDLE};
        false -> dispatch(Message, Members)
    end.

dispatch({run, Command}, Members) ->
    Result = Command(),
    case Result of {ok, _} -> notify(Members); _ -> ok end,
    {reply, Result, Members, ?IDLE};
dispatch({join, Pid, User}, Members) ->
    Updated = case maps:is_key(Pid, Members) of
        true -> Members;
        false ->
            erlang:monitor(process, Pid),
            New = Members#{Pid => User},
            notify(New),
            New
    end,
    {reply, {ok, sets:size(sets:from_list(maps:values(Updated)))}, Updated, ?IDLE}.

notify(Members) ->
    maps:foreach(fun(Pid, _) -> Pid ! {kanbeam_changed, nil} end, Members).

handle_cast(changed, Members) ->
    notify(Members),
    {noreply, Members, ?IDLE};
handle_cast(_, Members) -> {noreply, Members, ?IDLE}.
handle_info({'DOWN', _, process, Pid, _}, Members) ->
    Updated = maps:remove(Pid, Members),
    notify(Updated),
    {noreply, Updated, ?IDLE};
handle_info(timeout, Members) when map_size(Members) =:= 0 -> {stop, normal, Members};
handle_info(_, Members) -> {noreply, Members, ?IDLE}.
