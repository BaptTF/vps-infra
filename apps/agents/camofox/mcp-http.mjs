import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import express from "express";
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { loadMcpConfig } from "./lib/config.mjs";
import { TOOL_DEFS, runTool, adaptResponse } from "./lib/tool-contracts.mjs";

const __dirname = dirname(fileURLToPath(import.meta.url));
const VERSION = JSON.parse(readFileSync(join(__dirname, "package.json"), "utf8")).version;
const CONFIG = loadMcpConfig();
const BASE_URL = process.env.CAMOFOX_BASE_URL || `http://127.0.0.1:${CONFIG.port}`;
const USER_ID = process.env.CAMOFOX_USER_ID || "bifrost-mcp";
const SESSION_KEY = process.env.CAMOFOX_SESSION_KEY || "default";
const PORT = Number(process.env.MCP_HTTP_PORT || 8080);

function createMcpServer() {
  const server = new Server(
    { name: "camofox-browser", version: VERSION },
    { capabilities: { tools: {} } },
  );

  server.setRequestHandler(ListToolsRequestSchema, async () => ({
    tools: TOOL_DEFS.map((t) => ({
      name: t.name,
      description: t.description,
      inputSchema: t.inputSchema,
    })),
  }));

  server.setRequestHandler(CallToolRequestSchema, async (req) => {
    const { name, arguments: args } = req.params;
    const def = TOOL_DEFS.find((t) => t.name === name);
    if (!def) {
      return { isError: true, content: [{ type: "text", text: `Unknown tool: ${name}` }] };
    }
    try {
      const { spec, payload } = await runTool(
        name,
        args || {},
        { userId: USER_ID, sessionKey: SESSION_KEY },
        BASE_URL,
        CONFIG,
      );
      return { content: adaptResponse(spec, payload) };
    } catch (err) {
      return { isError: true, content: [{ type: "text", text: `camofox error: ${err.message}` }] };
    }
  });

  return server;
}

const app = express();
app.use(express.json({ limit: "4mb" }));

app.get("/health", (_req, res) => {
  res.json({ ok: true, version: VERSION, tools: TOOL_DEFS.length });
});

app.post("/mcp", async (req, res) => {
  const server = createMcpServer();
  const transport = new StreamableHTTPServerTransport({ sessionIdGenerator: undefined });
  res.on("close", () => {
    transport.close().catch(() => {});
    server.close().catch(() => {});
  });
  try {
    await server.connect(transport);
    await transport.handleRequest(req, res, req.body);
  } catch (err) {
    if (!res.headersSent) {
      res.status(500).json({
        jsonrpc: "2.0",
        error: { code: -32603, message: err.message },
        id: null,
      });
    }
  }
});

app.get("/mcp", (_req, res) => res.status(405).end());
app.delete("/mcp", (_req, res) => res.status(405).end());

app.listen(PORT, "0.0.0.0", () => {
  console.log(`[camofox-mcp-http] v${VERSION} listening on :${PORT}/mcp -> ${BASE_URL}`);
});
