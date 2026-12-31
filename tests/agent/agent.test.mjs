// Runs the real agent script and checks that a location it saved always
// reaches the server exactly once. `npm run test:agent`; needs PowerShell
// (powershell.exe on Windows, pwsh elsewhere, or set DT_PWSH).
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { randomUUID } from "node:crypto";
import * as fs from "node:fs";
import os from "node:os";
import path from "node:path";

const here = import.meta.dirname;
const agent = path.resolve(here, "../../public/agent/devicetracker-agent.ps1");
const windows = process.platform === "win32";
const shell = process.env.DT_PWSH ?? (windows ? "powershell.exe" : "pwsh");
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
let nextPort = 47700;

async function setup(t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "dt agent ")); // space on purpose
  const dir = path.join(root, "DeviceTracker");
  const queue = path.join(dir, "queue", "dev1");
  fs.mkdirSync(queue, { recursive: true });
  const acked = path.join(root, "acked.txt");
  fs.writeFileSync(acked, "");

  const s = { root, dir, queue, mode: "ok", rows: new Map(), batches: [], duplicates: 0 };
  const server = createServer(async (req, res) => {
    let raw = "";
    for await (const chunk of req) raw += chunk;
    const reply = (code, body) => {
      res.writeHead(code, { "Content-Type": "application/json" });
      res.end(JSON.stringify(body));
    };
    if (s.mode === "offline") return req.socket.destroy();
    if (s.mode === "error") return reply(500, { error: "boom" });
    if (s.mode === "unauthorized") return reply(401, { error: "Unauthorized" });
    const { locations } = JSON.parse(raw);
    s.batches.push(locations.length);
    const accepted = [];
    const rejected = [];
    for (const l of locations) {
      if (l.lat > 90) {
        rejected.push({ id: l.id, error: "bad lat" });
        continue;
      }
      if (s.mode === "partial" && accepted.length >= 1) continue;
      if (s.rows.has(l.id)) s.duplicates++;
      s.rows.set(l.id, l);
      accepted.push(l.id);
    }
    // Stored, but the connection dies before the agent hears about it.
    if (s.mode === "lose-reply") return req.socket.destroy();
    reply(200, { accepted, rejected });
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));

  const browser = path.join(root, windows ? "browser.cmd" : "browser.sh");
  const fake = path.join(here, "fake-browser.mjs");
  fs.writeFileSync(
    browser,
    windows
      ? `@"${process.execPath}" "${fake}" %*\r\n`
      : `#!/bin/sh\nexec "${process.execPath}" "${fake}" "$@"\n`,
    { mode: 0o755 },
  );
  fs.writeFileSync(path.join(dir, "browser-location-allowed"), "");
  fs.writeFileSync(
    path.join(dir, "config.json"),
    JSON.stringify({
      deviceId: "dev1",
      secret: "s3cret",
      baseUrl: `http://127.0.0.1:${server.address().port}`,
      port: nextPort++,
      browserPath: browser,
    }),
  );

  s.start = (...args) => {
    const child = spawn(
      shell,
      ["-NoProfile", ...(windows ? ["-ExecutionPolicy", "Bypass"] : []), "-File", agent, ...args],
      { env: { ...process.env, LOCALAPPDATA: root, DT_TEST_ACKED: acked }, windowsHide: true },
    );
    child.output = "";
    child.stdout.on("data", (d) => (child.output += d));
    child.stderr.on("data", (d) => (child.output += d));
    child.done = new Promise((r) => child.on("exit", (code) => r({ code, output: child.output })));
    return child;
  };
  s.run = (...args) => s.start(...args).done;
  s.queued = () => fs.readdirSync(queue).filter((f) => f.endsWith(".json"));
  s.rejected = () => fs.readdirSync(path.join(dir, "rejected"));
  s.acked = () => fs.readFileSync(acked, "utf8").split("\n").filter(Boolean);
  s.put = (name, over = {}) => {
    const l = { id: randomUUID(), capturedAt: "2026-01-02T03:04:05.678Z", lat: 1, lng: 2, accuracyMeters: 5, source: "gps", ...over };
    fs.writeFileSync(path.join(queue, name), JSON.stringify(l));
    return l;
  };
  t.after(() => {
    server.closeAllConnections();
    server.close();
    fs.rmSync(root, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
  });
  return s;
}

test("agent", { concurrency: 3 }, async (t) => {
  const it = (name, fn, opts = {}) => t.test(name, { timeout: 120_000, ...opts }, async (t) => fn(await setup(t)));

  await Promise.all([
    it("online: one run delivers one location", async (s) => {
      const { code, output } = await s.run();
      assert.equal(code, 0, output);
      assert.equal(s.rows.size, 1, output);
      assert.deepEqual([...s.rows.keys()], s.acked());
      assert.equal(s.queued().length, 0);
    }),

    it("lost Wi-Fi: locations wait on disk and keep their original time", async (s) => {
      s.mode = "offline";
      for (let i = 0; i < 3; i++) assert.equal((await s.run()).code, 0);
      assert.equal(s.queued().length, 3);
      const saved = s.queued().map((f) => JSON.parse(fs.readFileSync(path.join(s.queue, f), "utf8")));
      s.mode = "ok";
      await s.run("-FlushOnly");
      assert.equal(s.queued().length, 0);
      for (const l of saved) assert.deepEqual(s.rows.get(l.id), l);
    }),

    it("lost reply: the location is resent under the same id", async (s) => {
      s.mode = "lose-reply";
      await s.run();
      assert.equal(s.rows.size, 1);
      assert.equal(s.queued().length, 1);
      s.mode = "ok";
      await s.run("-FlushOnly");
      assert.equal(s.rows.size, 1);
      assert.ok(s.duplicates >= 1);
      assert.equal(s.queued().length, 0);
    }),

    ...["error", "unauthorized"].map((mode) =>
      it(`server answers "${mode}": nothing is deleted`, async (s) => {
        s.put("a.json");
        s.mode = mode;
        await s.run("-FlushOnly");
        assert.equal(s.queued().length, 1);
      }),
    ),

    it("partly accepted batch: only confirmed ids are deleted", async (s) => {
      s.put("a.json");
      s.put("b.json");
      s.mode = "partial";
      const child = s.start("-FlushOnly");
      while (s.batches.length < 1) await sleep(5);
      s.mode = "error";
      await child.done;
      assert.equal(s.rows.size + s.queued().length, 2);
    }),

    it("long offline spell: a large backlog goes up in batches", async (s) => {
      for (let i = 0; i < 250; i++) s.put(`${String(i).padStart(4, "0")}.json`);
      await s.run("-FlushOnly");
      assert.deepEqual(s.batches, [100, 100, 50]);
      assert.equal(s.rows.size, 250);
      assert.equal(s.queued().length, 0);
    }),

    it("damaged and refused files are set aside without blocking good ones", async (s) => {
      fs.writeFileSync(path.join(s.queue, "0.json"), '{"id":"x');
      fs.writeFileSync(path.join(s.queue, "1.json"), "");
      s.put("2.json", { lat: 999 });
      const good = s.put("3.json");
      const { output } = await s.run("-FlushOnly");
      assert.deepEqual([...s.rows.keys()], [good.id], output);
      assert.equal(s.rejected().length, 3);
      assert.equal(s.queued().length, 0);
    }),

    it("killed between write and rename: the location is recovered", async (s) => {
      const whole = s.put("a.json.tmp");
      fs.writeFileSync(path.join(s.queue, "b.json.tmp"), '{"id":"cut o');
      await s.run("-FlushOnly");
      assert.deepEqual([...s.rows.keys()], [whole.id]);
      assert.equal(s.rejected().length, 1);
    }),

    it("overlapping runs: the second one steps aside", async (s) => {
      const results = await Promise.all([s.run(), s.run()]);
      const busy = results.filter((r) => r.output.includes("Another run is in progress"));
      assert.equal(s.rows.size, 2 - busy.length);
      assert.equal(s.duplicates, 0);
    }),

    it("frozen mid-run like sleep: finishes after waking", async (s) => {
      for (let i = 0; i < 4; i++) {
        const child = s.start();
        await sleep(400 + i * 350);
        child.kill("SIGSTOP");
        await sleep(3000);
        child.kill("SIGCONT");
        await child.done;
      }
      await s.run("-FlushOnly");
      assert.equal(s.acked().length, 4);
      assert.deepEqual([...s.rows.keys()].sort(), s.acked().sort());
    }, { skip: windows && "needs SIGSTOP" }),

    it("killed at random moments on a bad network: nothing saved is lost", async (s) => {
      const modes = ["ok", "offline", "lose-reply", "error"];
      let killed = 0;
      for (let i = 0; i < 24; i++) {
        s.mode = modes[i % modes.length];
        const child = s.start();
        const timer = setTimeout(() => child.kill("SIGKILL"), 300 + Math.random() * 2200);
        if ((await child.done).code === null || child.killed) killed++;
        clearTimeout(timer);
      }
      await sleep(500);
      s.mode = "ok";
      const { output } = await s.run("-FlushOnly");
      assert.equal(s.queued().length, 0, output);
      const missing = s.acked().filter((id) => !s.rows.has(id));
      assert.deepEqual(missing, []);
      assert.ok(killed > 0 && s.acked().length > 0, `killed ${killed}, saved ${s.acked().length}`);
      console.log(`# killed ${killed} of 24 runs, ${s.acked().length} saved, ${s.rows.size} delivered, ${missing.length} lost`);
    }),
  ]);
});
