// Serve the actual Constance route and tool registry against an ephemeral
// Postgres. No Next dev server, .env files, proxy, pin, secret, or user data.
const http = require("node:http");
const fs = require("node:fs");
const path = require("node:path");
const { Readable } = require("node:stream");
const [source, portFile] = process.argv.slice(2);
const url = new URL(process.env.DATABASE_URL);
if (url.hostname !== "127.0.0.1" || url.pathname !== "/golos_fixture" || !url.port ||
    url.search || !process.env.AGENT_API_KEY?.startsWith("fixture-")) throw new Error("Expected local fixture");
const handler = require(path.join(source, "app/api/mcp/[transport]/route.ts")).POST;
let dropped = false;
const server = http.createServer(async (request, response) => {
  if (request.url !== "/api/mcp/mcp" || request.method !== "POST") {
    response.writeHead(404).end();
    return;
  }
  try {
    const data = [];
    for await (const chunk of request) data.push(chunk);
    const result = await handler(new Request("http://" + request.headers.host + request.url, {
      method: "POST", headers: request.headers, body: Buffer.concat(data)
    }));
    // Let the actual MCP server finish the database commit, then cut the
    // transport before a single response header reaches the Swift client.
    const rpc = JSON.parse(Buffer.concat(data).toString("utf8"));
    if (!dropped && result.ok && rpc.params?.name === "create_task" &&
        rpc.params?.arguments?.title === "Резерв сцены") {
      await result.arrayBuffer();
      dropped = true;
      fs.writeFileSync(portFile + ".dropped", "after-create");
      response.destroy();
      return;
    }
    response.writeHead(result.status, Object.fromEntries(result.headers.entries()));
    if (result.body) Readable.fromWeb(result.body).pipe(response);
    else response.end();
  } catch (error) {
    console.error("Synthetic MCP request failed", error.name);
    response.writeHead(500).end();
  }
});
server.listen(0, "127.0.0.1", () => fs.writeFileSync(portFile, String(server.address().port)));
