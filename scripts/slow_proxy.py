"""TCP proxy that imitates a distant server, for speed tests.
usage: slow_proxy.py LISTEN TARGET RTT_MS PER_CONN_MBps TOTAL_MBps MAX_CONNS (0 = unlimited)"""
import asyncio, sys, time
listen, target, rtt, per, total, most = [float(x) for x in sys.argv[1:7]]
live = 0
class Bucket:
    def __init__(s, mbps): s.rate, s.t = mbps * 1e6, 0
    def delay(s, n):
        if not s.rate: return 0
        now = time.monotonic(); s.t = max(s.t, now) + n / s.rate; return s.t - now
shared = [Bucket(total), Bucket(total)]
async def pump(r, w, buckets):
    q = asyncio.Queue(256)
    async def read():
        try:
            while d := await r.read(16384):
                wait = max(b.delay(len(d)) for b in buckets)
                await q.put((time.monotonic() + wait + rtt / 2000, d))
                if wait > 0.01: await asyncio.sleep(wait)
        except OSError: pass
        await q.put((0, b""))
    t = asyncio.create_task(read())
    try:
        while True:
            at, d = await q.get()
            if not d: break
            if (s := at - time.monotonic()) > 0: await asyncio.sleep(s)
            w.write(d); await w.drain()
        w.write_eof()
    except OSError: pass
    await t
async def serve(r, w):
    global live
    if most and live >= most: w.close(); return
    live += 1
    try:
        r2, w2 = await asyncio.open_connection("127.0.0.1", int(target))
        await asyncio.gather(pump(r, w2, [Bucket(per), shared[0]]), pump(r2, w, [Bucket(per), shared[1]]))
        w2.close()
    finally: live -= 1; w.close()
async def main():
    async with await asyncio.start_server(serve, "127.0.0.1", int(listen)) as s: await s.serve_forever()
asyncio.run(main())
