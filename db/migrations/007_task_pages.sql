CREATE FUNCTION task_card(t tasks) RETURNS jsonb LANGUAGE sql STABLE AS $$
  SELECT jsonb_build_object('id',t.id,'title',t.title,'description',t.description,'priority',t.priority,
    'assignee',coalesce(t.assignee,''),'position',t.position,'lane',t.lane_id,
    'completed',t.completed_at,'archived',t.archived_at,
    'labels',coalesce((SELECT jsonb_agg(tl.label_id ORDER BY tl.label_id) FROM task_labels tl
      WHERE tl.board_id=t.board_id AND tl.task_id=t.id),'[]'))
$$;

CREATE FUNCTION task_matches_labels(target text, item text, required text[])
RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT NOT EXISTS (
    SELECT FROM unnest(required) AS selected(id) WHERE NOT EXISTS (
      SELECT FROM task_labels tl WHERE tl.board_id=target AND tl.task_id=item AND tl.label_id=selected.id
    )
  )
$$;

CREATE FUNCTION active_lane_page(target text, lane text, after_position integer, required text[])
RETURNS jsonb LANGUAGE sql STABLE AS $$
  WITH page AS MATERIALIZED (
    SELECT t FROM tasks t WHERE t.board_id=target AND t.lane_id=lane AND t.archived_at IS NULL
      AND t.position>after_position AND task_matches_labels(target,t.id,required)
    ORDER BY t.position LIMIT 21
  )
  SELECT jsonb_build_object('tasks',coalesce((SELECT jsonb_agg(task_card(p.t) ORDER BY (p.t).position)
    FROM (SELECT t FROM page ORDER BY (t).position LIMIT 20) p),'[]'),
    'next',CASE WHEN count(*)>20 THEN max((t).position) FILTER (WHERE (t).position<(
      SELECT max((p.t).position) FROM page p)) END) FROM page
$$;

CREATE FUNCTION board_snapshot(actor_id text, target text, required text[])
RETURNS text LANGUAGE sql STABLE AS $$
  SELECT jsonb_build_object('id',b.id,'title',b.title,'version',b.version,'role',m.role,
    'archive_days',b.archive_days,'archived',(SELECT count(*) FROM tasks t WHERE t.board_id=b.id AND t.archived_at IS NOT NULL),
    'lanes',coalesce((SELECT jsonb_agg(active_lane_page(b.id,l.id,-1,required) ||
      jsonb_build_object('id',l.id,'title',l.title,'completes',l.completes_tasks,
        'total',(SELECT count(*) FROM tasks t WHERE t.board_id=b.id AND t.lane_id=l.id AND t.archived_at IS NULL))
      ORDER BY l.position) FROM lanes l WHERE l.board_id=b.id),'[]'),
    'labels',coalesce((SELECT jsonb_agg(to_jsonb(l)-'board_id' ORDER BY lower(l.name),l.id)
      FROM labels l WHERE l.board_id=b.id),'[]'),
    'members',(SELECT jsonb_agg(jsonb_build_object('id',a.id,'name',a.name,'email',a.email,'role',p.role) ORDER BY a.name,a.id)
      FROM members p JOIN accounts a ON a.id=p.account_id WHERE p.board_id=b.id),
    'history',coalesce((SELECT jsonb_agg(to_jsonb(h) ORDER BY h.version DESC)
      FROM (SELECT c.version,c.action,c.subject,a.name,
        to_char(c.created_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI') AS date
        FROM changes c JOIN accounts a ON a.id=c.account_id WHERE c.board_id=b.id
        ORDER BY c.version DESC LIMIT 30) h),'[]'))::text
  FROM boards b JOIN members m ON m.board_id=b.id AND m.account_id=actor_id WHERE b.id=target
$$;

CREATE FUNCTION board_archive_page(actor_id text, target text, cursor_id text, search text,
                                  lane text, priority_value text, required text[])
RETURNS text LANGUAGE sql STABLE AS $$
  SELECT jsonb_build_object('version',b.version,'tasks',results.tasks,'next',results.next)::text
  FROM boards b JOIN members m ON m.board_id=b.id AND m.account_id=actor_id
  CROSS JOIN LATERAL (
    WITH page AS MATERIALIZED (
      SELECT t FROM tasks t WHERE t.board_id=b.id AND t.archived_at IS NOT NULL
        AND (cursor_id='' OR (t.archived_at,t.id)<(
          SELECT c.archived_at,c.id FROM tasks c WHERE c.board_id=b.id AND c.id=cursor_id AND c.archived_at IS NOT NULL
        ))
        AND (search='' OR strpos(lower(t.title),lower(search))>0 OR strpos(lower(t.description),lower(search))>0)
        AND (lane='' OR t.lane_id=lane) AND (priority_value='' OR t.priority=priority_value)
        AND task_matches_labels(b.id,t.id,required)
      ORDER BY t.archived_at DESC,t.id DESC LIMIT 26
    ), shown AS (
      SELECT t FROM page ORDER BY (t).archived_at DESC,(t).id DESC LIMIT 25
    )
    SELECT coalesce((SELECT jsonb_agg(task_card(s.t) ORDER BY (s.t).archived_at DESC,(s.t).id DESC)
      FROM shown s),'[]') AS tasks,
      CASE WHEN (SELECT count(*) FROM page)>25
        THEN (SELECT (s.t).id FROM shown s ORDER BY (s.t).archived_at,(s.t).id LIMIT 1) END AS next
  ) results
  WHERE b.id=target
$$;
