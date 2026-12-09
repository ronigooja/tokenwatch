# Tokenwatch snapshot MCP server

Read-only stdio MCP tools for Tokenwatch snapshots. Install with `pip install ./mcp`, or run with `uvx --from <path-to-mcp> tokenwatch-mcp`.

Set `TOKENWATCH_URL` to the Tokenwatch base URL and `TOKENWATCH_TOKEN` to its bearer token. Supply secrets through your client environment or a private configuration, not a repository. Example client configuration (replace placeholders using your client's secret injection):

```json
{
  "mcpServers": {
    "tokenwatch": {
      "command": "tokenwatch-mcp",
      "env": {
        "TOKENWATCH_URL": "${TOKENWATCH_URL}",
        "TOKENWATCH_TOKEN": "${TOKENWATCH_TOKEN}"
      }
    }
  }
}
```

Placeholder expansion depends on the MCP client. All timestamps are UTC ISO timestamps.

- `list_snapshot_coins(query?)`: optionally filter id or symbol by case-insensitive substring. Use the returned opaque `id` as `coin_id`.
- `list_snapshots(coin_id, limit?, offset?)`: list snapshots; limit defaults to 100 and is capped at 500; offset defaults to 0.
- `get_snapshot(snapshot_id)`: retrieve a snapshot and entity rows.
- `get_balance_curve(coin_id, entity_ids, start?, end?)`: retrieve 1-100 entity series, optionally bounded by inclusive UTC dates in `YYYY-MM-DD` format.
