"""Measure authenticated reads and writes on a disposable migrated test database."""
import math
import os
import secrets
import statistics
import time
from uuid import uuid4

import psycopg
import requests


def sample(label, count, operation):
    durations = []
    for i in range(count):
        start = time.perf_counter()
        operation(i)
        durations.append((time.perf_counter() - start) * 1000)
    print(f"{label} n={count}, median={statistics.median(durations):.1f} ms, "
          f"p95={sorted(durations)[math.ceil(.95*count)-1]:.1f} ms")


def main():
    base = os.environ["APP_ORIGIN"]
    with requests.Session() as client, psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as db:
        client.headers["Origin"] = base
        credentials = dict(name="Performance", email=uuid4().hex+"@example.test", password=secrets.token_urlsafe())
        for action in ("register","login"):
            client.post(base+"/api/auth/"+action, data=credentials).raise_for_status()
        response = client.post(base+"/api/boards",data=dict(title="Benchmark",key=uuid4().hex))
        response.raise_for_status()
        board = response.json()["next"].split("/")[-1]
        url = base+"/api/boards/"+board
        try:
            lanes = db.execute("select id from lanes where board_id=%s order by position",(board,)).fetchall()
            with db.transaction():
                for i,(lane,) in enumerate(lanes):
                    db.execute("insert into tasks(board_id,lane_id,position,title,priority,description) "
                               "select %s,%s,n,'Tarefa ' || n,'medium',repeat('texto ',12) from generate_series(0,%s) n",
                               (board,lane,333 if i==0 else 332))
            assert sum(len(lane["tasks"]) for lane in client.get(url).json()["lanes"]) == 1000
            sample("GET JSON / 1000 tasks",30,lambda _:client.get(url).raise_for_status())
            sample("GET Lustre HTML / 1000 tasks",20,lambda _:client.get(base+"/b/"+board).raise_for_status())
            def rename(i):
                client.post(url,data=dict(action="board.rename",title=f"Iteration {i}",version=i+1,key=uuid4().hex)).raise_for_status()
            sample("POST versioned rename",30,rename)
            for (line,) in db.execute("explain (analyze,buffers) select id,title from tasks where lane_id=%s order by position",
                                      (lanes[0][0],)):
                print(line)
        finally:
            db.execute("delete from boards where id=%s", (board,))


if __name__ == "__main__":
    main()
