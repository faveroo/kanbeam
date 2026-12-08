"""Measure authenticated reads and writes on a disposable migrated test database."""
import math
import os
import secrets
import statistics
import time
from concurrent.futures import ThreadPoolExecutor
from uuid import uuid4

import psycopg
import requests
from playwright.sync_api import sync_playwright


def sample(label, count, operation):
    durations = []
    sizes = []
    for i in range(count):
        start = time.perf_counter()
        response = operation(i)
        durations.append((time.perf_counter() - start) * 1000)
        response.raise_for_status()
        sizes.append(len(response.content))
    print(f"{label} n={count}, median={statistics.median(durations):.1f} ms, "
          f"p95={sorted(durations)[math.ceil(.95*count)-1]:.1f} ms, "
          f"median_body={statistics.median(sizes):.0f} bytes", flush=True)


def exercise(client, db, browser, base, active, archived):
    print(f"\nactive={active} archived={archived}", flush=True)
    response = client.post(base+"/api/boards", data=dict(title="Benchmark",key=uuid4().hex), timeout=10)
    response.raise_for_status()
    board = response.json()["next"].split("/")[-1]
    url = base+"/api/boards/"+board
    html = base+"/b/"+board
    try:
        lanes = [row[0] for row in db.execute("select id from lanes where board_id=%s order by position",(board,))]
        for i,lane in enumerate(lanes):
            db.execute("""insert into tasks(board_id,lane_id,position,title,priority,description,archived_at)
                select %s,%s,n,'Tarefa '||n,'medium',repeat('texto ',12),
                  case when n>=%s then now()-interval '1 day'-mod(n,365)*interval '1 day' end
                from generate_series(0,%s) n""",
                (board,lane,(active+2-i)//3,(active+2-i)//3+(archived+2-i)//3-1))
        db.execute("vacuum analyze tasks")
        snapshot = client.get(url,timeout=10).json()
        assert sum(lane["total"] for lane in snapshot["lanes"]) == active
        assert snapshot["archived"] == archived
        assert sum(len(lane["tasks"]) for lane in snapshot["lanes"]) <= 60
        cursor = client.get(url+"/archive",timeout=10).json()["next"]
        sample("snapshot",25,lambda _:client.get(url,timeout=10))
        sample("Lustre HTML",20,lambda _:client.get(html,timeout=10))
        sample("active next page",20,lambda _:client.get(url+"/lanes/"+lanes[0],params={"after":19},timeout=10))
        sample("archived next page",20,lambda _:client.get(url+"/archive",params={"after":cursor},timeout=10))

        def rename(i):
            return client.post(url,data=dict(action="board.rename",title=f"Iteration {i}",version=i+1,key=uuid4().hex),timeout=10)

        sample("versioned rename",20,rename)
        cookies = client.cookies.get_dict()
        started = time.perf_counter()
        with ThreadPoolExecutor(8) as pool:
            responses = list(pool.map(lambda n: requests.post(url, cookies=cookies, headers={"Origin":base},timeout=10,
                data=dict(action="board.rename",title=f"Concurrent {n}",version=21,key=uuid4().hex)).status_code, range(8)))
        assert sorted(responses) == [200]+[409]*7, responses
        print(f"8 concurrent writes: {1000*(time.perf_counter()-started):.1f} ms, 1 commit and 7 conflicts")

        if browser:
            context = browser.new_context(viewport={"width":1440,"height":900})
            try:
                context.add_cookies([{"name":key,"value":value,"url":base} for key,value in cookies.items()])
                page = context.new_page()
                cdp = context.new_cdp_session(page)
                cdp.send("HeapProfiler.enable")
                page.goto(html,wait_until="load")
                page.wait_for_function("document.querySelector('#sync').textContent === '1 online'")
                cdp.send("HeapProfiler.collectGarbage")
                heap = cdp.send("Runtime.getHeapUsage")["usedSize"]
                load = page.evaluate("performance.getEntriesByType('navigation')[0].loadEventEnd")
                print(f"Chromium load={load:.1f} ms, JS heap={heap/1024:.0f} KiB, DOM cards={page.locator('.card').count()}")
            finally:
                context.close()
        for name, query, params in [
            ("active keyset", """select id,title from tasks where board_id=%s and lane_id=%s
               and archived_at is null and position>19 order by position limit 21""",(board,lanes[0])),
            ("archive keyset", """select id,title from tasks where board_id=%s and archived_at is not null
               and (archived_at,id)<(select archived_at,id from tasks where board_id=%s and id=%s)
               order by archived_at desc,id desc limit 26""",(board,board,cursor)),
            ("snapshot total", "select board_snapshot(%s,%s,'{}')",
             (db.execute("select account_id from members where board_id=%s and role='owner'",(board,)).fetchone()[0],board)),
        ]:
            print(name)
            for (line,) in db.execute("explain (analyze,buffers) "+query,params):
                print(line)
    finally:
        db.execute("delete from boards where id=%s", (board,))


def main():
    base = os.environ["APP_ORIGIN"]
    with requests.Session() as client, psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as db:
        client.headers["Origin"] = base
        credentials = dict(name="Performance", email=uuid4().hex+"@example.test", password=secrets.token_urlsafe())
        for action in ("register","login"):
            client.post(base+"/api/auth/"+action, data=credentials, timeout=10).raise_for_status()
        with sync_playwright() as playwright:
            browser = None if os.getenv("BENCHMARK_NO_BROWSER") else playwright.chromium.launch(executable_path=os.getenv("CHROMIUM_PATH"))
            try:
                for active,archived in [(1000,1000), (4000,6000), (20000,30000), (2000,100000)]:
                    exercise(client,db,browser,base,active,archived)
            finally:
                if browser:
                    browser.close()


if __name__ == "__main__":
    main()
