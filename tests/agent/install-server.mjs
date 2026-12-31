// Minimal website for windows-install.ps1: serves the agent scripts and writes
// the id of every location it receives to a file.
import { createServer } from "node:http";
import { appendFileSync, readFileSync } from "node:fs";
import path from "node:path";

const [port, received] = process.argv.slice(2);
const agentDir = path.resolve(import.meta.dirname, "../../public/agent");

createServer(async (req, res) => {
  let raw = "";
  for await (const chunk of req) raw += chunk;
  if (req.method === "GET") {
    res.writeHead(200, { "Content-Type": "text/plain" });
    return res.end(readFileSync(path.join(agentDir, path.basename(req.url))));
  }
  if (req.url === "/api/enroll") {
    res.writeHead(201, { "Content-Type": "application/json" });
    return res.end(JSON.stringify({ deviceId: "dev1", secret: "s3cret" }));
  }
  const ids = JSON.parse(raw).locations.map((l) => l.id);
  for (const id of ids) appendFileSync(received, id + "\r\n");
  res.writeHead(200, { "Content-Type": "application/json" });
  res.end(JSON.stringify({ accepted: ids, rejected: [] }));
}).listen(Number(port), "127.0.0.1");
