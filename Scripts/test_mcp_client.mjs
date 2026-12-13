// Companion for test_mcp_clients.py. Only the Python harness changes grants.
// The SDK owns the MCP transport. stdin here carries test cases from the harness.
import { createInterface } from "node:readline";
import { Client } from "@modelcontextprotocol/client";
import { StdioClientTransport } from "@modelcontextprotocol/client/stdio";

const [command, mode] = process.argv.slice(1);
const home = process.env.PAPERISLE_HOME;
if (!home || home !== process.env.HOME || !command || !["auto", "legacy"].includes(mode)) {
    throw new Error("Run through the isolated SDK harness");
}
const transport = new StdioClientTransport({ command, args: [], cwd: home,
    env: { HOME: home, PAPERISLE_HOME: home } });
const client = new Client({ name: "paperisle-sdk-test", version: "1.0.0" },
    { versionNegotiation: { mode } });
const send = value => process.stdout.write(JSON.stringify(value) + "\n");
try {
    await client.connect(transport);
    send({ version: client.getNegotiatedProtocolVersion(), name: client.getServerVersion()?.name,
        tools: (await client.listTools()).tools });
    for await (const line of createInterface({ input: process.stdin, crlfDelay: Infinity })) {
        const result = await client.callTool(JSON.parse(line));
        send({ isError: result.isError, content: result.content });
    }
} finally {
    await client.close();
}
