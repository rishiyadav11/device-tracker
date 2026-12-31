// Stands in for Edge/Chrome: opens the agent's local page like a browser would
// and hands back a location. Every id the agent confirms having saved is
// written to acked.txt, which the tests compare with what the server received.
import { appendFileSync } from "node:fs";

const url = new URL(process.argv.find((a) => a.startsWith("--app=")).slice(6));
const html = await (await fetch(url)).text();
const token = html.match(/token = "(\w+)"/)[1];
const res = await fetch(`${url.origin}/fix?t=${token}`, {
  method: "POST",
  body: JSON.stringify({ lat: 28.61, lng: 77.2, accuracyMeters: 20, timestamp: Date.now() }),
});
const { id } = await res.json();
appendFileSync(process.env.DT_TEST_ACKED, id + "\n");
