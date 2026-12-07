-module(kanbeam_room_sup).
-behaviour(supervisor).
-export([start/0, init/1, room/1]).

start() ->
    case supervisor:start_link({local, ?MODULE}, ?MODULE, []) of
        {ok, Pid} -> {ok, {started, Pid, nil}};
        {error, _} -> {error, {init_failed, <<"Room supervisor unavailable">>}}
    end.

init([]) ->
    Child = #{id => room, start => {kanbeam_room, start_link, []},
              restart => transient, shutdown => 5000},
    {ok, {#{strategy => simple_one_for_one, intensity => 10, period => 5}, [Child]}}.

room(Board) ->
    case global:whereis_name({kanbeam_room, Board}) of
        undefined ->
            case supervisor:start_child(?MODULE, [Board]) of
                {error, {already_started, Pid}} -> {ok, Pid};
                Other -> Other
            end;
        Pid -> {ok, Pid}
    end.
