# MCP Server for External AI Assistants

Sure includes a Model Context Protocol (MCP) server endpoint that allows external AI assistants like Claude.ai, Claude Desktop, GPT agents, or custom AI clients to query and act on your financial data.

## What is MCP?

[Model Context Protocol](https://modelcontextprotocol.io/) is a JSON-RPC 2.0 protocol that enables AI assistants to access structured data and tools from external applications. Instead of copying and pasting financial data into a chat window, your AI assistant can directly query Sure's data through a secure API.

This is useful when:
- You want to use an external AI assistant (Claude, GPT, custom agents) to analyze your Sure financial data
- You prefer to keep your LLM provider separate from Sure
- You're building custom AI agents that need access to financial tools

## Authentication Modes

Sure supports two ways to authenticate MCP clients:

### 1. OAuth 2.0 / dynamic client registration (recommended)

This is the best option for Claude.ai and other MCP clients that support OAuth. Sure exposes:

- `/.well-known/oauth-protected-resource`
- `/.well-known/oauth-authorization-server`
- `POST /register` for dynamic client registration

These endpoints let compatible MCP clients register a public OAuth client, redirect you back to Sure for sign-in, and receive a bearer token with the requested MCP scopes. Unless the client requests a narrower scope at registration, the legacy `read_write` scope is used.

### 2. Static bearer token via environment variables

This is the simpler fallback for custom agents, scripts, and deployments where you want to pin the MCP server to a specific Sure user.

Set these environment variables:

| Variable | Description | Example |
|----------|-------------|---------|
| `MCP_API_TOKEN` | Bearer token for authentication | `your-secret-token-here` |
| `MCP_USER_EMAIL` | Email of the Sure user whose data the assistant can access | `user@example.com` |
| `MCP_API_SCOPES` | Optional space-separated list of MCP scopes (defaults to legacy `read_write`) | `mcp:read transactions:categorise transactions:metadata` |

Both variables are required for the legacy token flow. OAuth clients using the
MCP discovery and dynamic registration endpoints do not need these variables.

### Generating a secure token

Generate a random token for `MCP_API_TOKEN`:

```bash
# macOS/Linux
openssl rand -base64 32

# Or use any secure password generator
```

### Choosing the user for static-token auth

The `MCP_USER_EMAIL` must match the email address of an existing, active Sure user. The AI assistant can access financial data according to that user's account permissions and the configured MCP scopes.

> [!CAUTION]
> The AI assistant can call the MCP tools available to the specified user. This includes reading financial data and write-capable tools such as statement import, goal/category/tag changes, transaction updates, and budget updates. Only set this for users you trust with your AI provider.

## Configuration

### Docker Compose

Add the environment variables to your `compose.yml`:

```yaml
x-rails-env: &rails_env
  MCP_API_TOKEN: your-secret-token-here
  MCP_USER_EMAIL: user@example.com
```

Both `web` and `worker` services inherit this configuration.

### Kubernetes (Helm)

Add the variables to your `values.yaml` or set them via Secrets:

```yaml
env:
  MCP_API_TOKEN: your-secret-token-here
  MCP_USER_EMAIL: user@example.com
```

Or create a Secret and reference it:

```yaml
envFrom:
  - secretRef:
      name: sure-mcp-credentials
```

## Protocol Details

The MCP endpoint is available at:

```
POST /mcp
```

### Authentication

MCP supports OAuth authorization-code flow for clients such as Claude Code.
Clients should discover the protected-resource metadata, register dynamically,
request the desired advertised scope(s), and send the resulting access token
as a Bearer token. The default for clients omitting scopes is legacy
`read_write`; prefer the narrowly scoped reconciliation grants below.

For self-hosted deployments or clients without OAuth support, requests may use
the legacy `MCP_API_TOKEN` as a Bearer token:

```
Authorization: Bearer <token>
```

That token can come from either:

- an OAuth authorization flow handled by the MCP client, or
- the static `MCP_API_TOKEN` environment variable described above.

### Supported Methods

Sure implements the following JSON-RPC 2.0 methods:

| Method | Description |
|--------|-------------|
| `initialize` | Protocol handshake, returns server info and capabilities |
| `tools/list` | Lists available financial tools with schemas |
| `tools/call` | Executes a tool with provided arguments |

A JSON-RPC notification (a message without an `id`, such as `notifications/initialized`) gets
`202 Accepted` with an empty body, as MCP's Streamable HTTP transport requires. A `tools/call`
sent as a notification doesn't run.

### Available Tools

The MCP endpoint exposes assistant tools and additional MCP-only reconciliation tools. Clients should treat `tools/list` as the source of truth: unavailable scopes and preview features are removed from both discovery and invocation.

At the time of writing, `tools/list` includes:

| Tool | Description |
|------|-------------|
| `get_transactions` | Search transactions with filters (exact names or ids), sorting by date or absolute amount, and pagination |
| `get_recurring_transactions` | Detected and manual recurring transactions (subscriptions, bills, salaries) with expected dates and per-currency totals |
| `get_accounts` | Accounts with ids and current balances; pass `include_balance_series: true` for a period-bounded history series |
| `get_holdings` | Query investment holdings |
| `get_balance_sheet` | Net worth, assets and liabilities with a configurable history period and interval |
| `get_income_statement` | Income and expenses for a period, with optional monthly series, prior-period comparison and account filtering |
| `get_budget` | Budget summary for a month, with optional prior months |
| `get_merchants` | Merchants with the ids `update_transaction` accepts and the exact names `get_transactions` filters on |
| `get_tags` | Tags with pagination |
| `get_categories` | Categories with hierarchy and pagination |
| `create_goal` | Create a savings goal linked to depository accounts |
| `set_opening_balance` | Set a manual account's opening balance and the date it applies from, reporting whether the current balance changes. Supports `dry_run` |
| `unmatch_transfer` | Unlink a confirmed or pending transfer (by either transaction's id) so a wrong match can be redone; rejects the pairing for auto-match by default. Supports `dry_run` |
| `update_transfer` | Switch a confirmed transfer into an investment or crypto account between an investment contribution (counted as spending) and a plain transfer, e.g. when a brokerage or crypto account only converts currency. Supports `dry_run` |
| `create_tag` / `update_tag` | Manage tags |
| `create_category` / `update_category` / `delete_category` | Manage categories: create, rename, recolor, move between parents, and delete (optionally moving transactions to a replacement) |
| `update_transaction` | Edit a transaction's metadata (name, notes, category, merchant, tags, investment activity label) |
| `get_transfer_match_candidates` | A transaction's current transfer (including a pending auto-match) or the transactions it could be matched with, as in the "Match transfer" dialog |
| `match_transfer` | Match a transaction as a transfer with an existing counterpart, or create the counterpart in a target account (e.g. a manual loan). Supports `dry_run` |
| `review_transfer` | Confirm or reject a pending auto-matched transfer |
| `update_budget` | Update budget allocations for a month |
| `get_rules` / `get_rule_options` | Transaction rules in readable form (ids resolved to names, latest run; paginated, with a text search), and the condition and action types a rule can use |
| `preview_rule` | Match count and a sample of matching transactions for a saved rule or an unsaved definition, without changing anything |
| `create_rule` / `update_rule` | Save a rule definition. Rules are always saved inactive, and changing an active rule's conditions or actions deactivates it. AI-backed actions are not available |
| `apply_rule` | Activate a rule and apply it. Requires the `preview_token` from `preview_rule`, `create_rule` or `update_rule` (never `get_rules`; it expires after 30 minutes) and refuses if the rule or its matches have changed; keeps hand-set values unless `override_locked: true` |
| `import_bank_statement` | Import bank statement data. Idempotent per `pdf_import_id`: a repeated call returns the existing import with `already_imported: true` instead of extracting again, and returns an error if that import belongs to a different account |
| `search_family_files` | Search documents uploaded through the import flow. Note this is the vector-store document index, not the Statement Vault — statements archived via `upload_account_statement` are not searchable through it |

When their AI feature is available, both AI-backed tools run in a worker. If no
worker polls that queue, or too many calls are already waiting, they answer
`isError` with a "busy, try again" message; `import_bank_statement` says to call
again with the same `pdf_import_id` when its extraction is still running.

### Scoped reconciliation tools

For a reconciliation-only agent, grant the following scopes instead of
`read_write`. Scope strings on OAuth dynamic registration (`scope`) and
`MCP_API_SCOPES` are space-separated. Grant `mcp:read` explicitly for read
tools, including previews. Pair each granular write scope with `mcp:read`
because write previews and receipts can include existing financial data.
The existing `read_write` scope remains unrestricted for compatibility;
do not give it to an agent that only needs reconciliation.

| Scope | Capability |
|---|---|
| `mcp:read` | Read accessible accounts, categories, merchants, tags, transactions, rules, transfer and budget previews |
| `transactions:categorise` | Set, clear and bulk-update categories |
| `transactions:metadata` | Set merchant, name, notes and tags |
| `transfers:write` | Confirm a previewed pair of existing transactions |
| `rules:write` | Save inactive category-only rules for review in Sure |
| `budgets:write` | Apply previewed changes to existing budget allocations |

For Luna, a conservative starting configuration is:

```dotenv
MCP_API_SCOPES="mcp:read transactions:categorise transactions:metadata"
```

The other three write scopes can be added later if needed. No narrow scope
permits deleting or creating transactions, changing amounts, creating a
transfer counterpart, or exposing the unrestricted legacy update tools.
Account permissions and family-scoped IDs are still enforced.

| Tool | Contract |
|---|---|
| `list_transactions` | Optional `uncategorised: true`, `updated_since` (inclusive ISO 8601), `start_date`, `end_date`, `page_size` (1–100), `cursor` or `page`. Returns transaction IDs, category/merchant/tag IDs, signed ledger amounts (positive outflow), currency, and microsecond `updated_at`. |
| `update_transaction_category` | Required `transaction_id`, `category_id` (null clears), `expected_updated_at` from a recent list. |
| `update_transaction_merchant` | Same contract, with `merchant_id` instead of category. |
| `update_transaction_metadata` | Required transaction ID and expected timestamp; optional `name`, `notes` (null clears), `tags` (complete list of tag IDs; empty clears). |
| `bulk_update_transaction_categories` | Up to 100 independent category updates. `dry_run` defaults to true. Atomic: any invalid, inaccessible or stale item aborts the entire request. |
| `list_uncategorised_summary` | Counts and separate positive income/expense totals, grouped by merchant, account and currency. No conversion across currencies. |
| `list_transaction_changes` | Coalesced current transaction state (`change: "upsert"`) plus deletion tombstones (`change: "deleted"`), from inclusive `since`, with cursor pagination. |
| `preview_transfer_match` | Exactly two accessible, writable transaction IDs; validates new or pending matches and issues a signed confirmation token. |
| `confirm_transfer_match` | Accepts only `preview_token` from a recent preview; rejects changes to either leg; never creates a counterpart. |
| `preview_rule` / `create_rule` | Existing historical match-count/sample preview and inactive rule creation; narrow rule credentials can only create category actions. Activate in the Rules UI after review. |
| `get_budget_pace` | Existing budget for `as_of` (ISO date, default today), actuals through that date, category rollover and remaining balances, uncategorised spend and elapsed/total days. |
| `preview_budget_allocation_changes` | Existing budget month and `categories: [{category_id, amount}]`; reports current and proposed allocations, including affected parents. |
| `update_budget_allocation` | Applies exactly the changes in a recent preview token, rejecting changed allocations. |

For example, list the first 25 uncategorised transactions:

```json
{"uncategorised": true, "page_size": 25, "updated_since": "2026-12-01T00:00:00Z"}
```

Pass the returned `next_cursor` with the same filters to fetch the next page
while `has_more` is true. Prefer cursors to page numbers if reconciling as
you page, because categorising rows changes the result set. Pass the exact
transaction timestamp back when updating, without dropping microseconds.

Successful scoped mutations return before/after values and a durable
`audit_id` (per item for bulk edits). Before/after snapshots and actor/family
are stored in `mcp_audits` in the same database transaction as the change.
Dry runs never persist audit rows. Transfer and budget preview tokens are
bound to the user and expire after 30 minutes.

The changes tool is a synchronization feed, not a complete historical event
log: multiple updates to one live transaction coalesce into its latest state.
Deletion tombstones begin when the migration is installed and cover normal
Rails ledger deletion paths; direct database deletes are not captured.
Keep a small overlapping `since` window and deduplicate by transaction ID
and timestamp to account for concurrent commits. Refresh account access
periodically; rows from accounts that are removed or become inaccessible
are intentionally not exposed, including their tombstones.

Budget previews require an existing budget; they do not bootstrap a month.
Pace uses Sure's budget actuals and rollover calculator, not estimates
computed by the assistant. Parent and inheriting-child rows are not additive.

### Preview Tools

These additional tools appear only when the MCP user has opted into preview
features (Settings → Preferences). Until then they are absent from `tools/list`,
and calling one by name returns an "Unknown tool" error. The Statement Vault
tools additionally require the user to be an admin or member, matching the
permissions enforced in the web UI.

| Tool | Description |
|------|-------------|
| `upload_account_statement` | Store a statement document (PDF/CSV/XLSX) in the Statement Vault; deduplicates by SHA-256 |
| `list_account_statements` | List vault documents with their SHA-256, period, linked account and review status |
| `get_account_statement` | One statement's details and its reconciliation checks against the ledger — present only once someone has entered the statement's opening/closing balances in the web UI, since nothing extracts them from the document. Does not return the file: stored documents are served only to a signed-in browser session |
| `get_statement_coverage` | Month-by-month statement coverage for an account: `covered`, `missing`, `mismatched`, `ambiguous`, `duplicate`, `not_expected`, each with a reconciliation status |
| `record_valuation` | Record an account's value on a date, with a required source citation |
| `get_valuations` | List recorded valuations newest first, including the citation stored in each entry's notes; the read pair for `record_valuation` |
| `get_insights` | Read the proactive insights feed (spending anomalies, cash-flow warnings, subscription audits and more) without marking anything read |
| `get_bills` | List bills, subscriptions and other recurring obligations with each one's current payment state |
| `get_bill_details` | One bill's full configuration, open occurrences, payment history, price-change history and cost analytics |
| `get_paycheck_plan` | Income plan sliced into pay periods: what is due before the next payday, what stays reserved for later bills, what is safe to spend |
| `get_bill_audit` | Deterministic bills review: possible duplicates, price changes, trials about to convert, upcoming renewals, long-overdue bills and undeclared recurring patterns |
| `create_bill` | Create a bill, subscription, installment plan or income schedule |
| `update_bill` | Update one bill's configuration; amount changes apply from today forward |
| `record_bill_payment` | Record a partial payment against a bill's open occurrence, or settle it in full |

Because tool calls never pass through the Bills pages' controllers, the bills
tools re-check the family's recurring-transactions feature gate (Settings →
Recurring transactions) and the MCP user's per-account access on every call.
With the feature disabled they return an error result instead of data, bills
tied to accounts the user cannot see are never returned, and the write tools
refuse series on accounts shared with the user read-only.

They exist for agents that maintain a document-backed record of a family's
wealth over time. See
[Wealth history with an external agent harness](../llm-guides/wealth-agent-harness.md).

## Example Requests

### Initialize

Handshake to verify protocol version and capabilities:

```bash
curl -X POST https://your-sure-instance/mcp \
  -H "Authorization: Bearer your-secret-token" \
  -H "Content-Type: application/json" \
  -d '{
    "jsonrpc": "2.0",
    "id": 1,
    "method": "initialize"
  }'
```

Response:

```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "result": {
    "protocolVersion": "2025-03-26",
    "capabilities": {
      "tools": {}
    },
    "serverInfo": {
      "name": "sure",
      "version": "1.0"
    }
  }
}
```

### List Tools

Get available tools with their schemas:

```bash
curl -X POST https://your-sure-instance/mcp \
  -H "Authorization: Bearer your-secret-token" \
  -H "Content-Type: application/json" \
  -d '{
    "jsonrpc": "2.0",
    "id": 2,
    "method": "tools/list"
  }'
```

Response includes tool names, descriptions, and JSON schemas for parameters.

### OAuth discovery

MCP clients that support OAuth can discover Sure's metadata automatically:

```bash
curl https://your-sure-instance/.well-known/oauth-protected-resource
curl https://your-sure-instance/.well-known/oauth-authorization-server
```

The authorization-server metadata includes:

- `authorization_endpoint`: `https://your-sure-instance/oauth/authorize`
- `token_endpoint`: `https://your-sure-instance/oauth/token`
- `registration_endpoint`: `https://your-sure-instance/register`
- `scopes_supported`: `read_write` and the granular reconciliation scopes described above

### Call a Tool

Execute a tool to get transactions:

```bash
curl -X POST https://your-sure-instance/mcp \
  -H "Authorization: Bearer your-secret-token" \
  -H "Content-Type: application/json" \
  -d '{
    "jsonrpc": "2.0",
    "id": 3,
    "method": "tools/call",
    "params": {
      "name": "get_transactions",
      "arguments": {
        "start_date": "2024-01-01",
        "end_date": "2024-01-31"
      }
    }
  }'
```

Response:

```json
{
  "jsonrpc": "2.0",
  "id": 3,
  "result": {
    "content": [
      {
        "type": "text",
        "text": "[{\"id\":\"...\",\"amount\":-45.99,\"date\":\"2024-01-15\",\"name\":\"Coffee Shop\"}]"
      }
    ]
  }
}
```

## Security Considerations

### Transient Session Isolation

The MCP controller creates a **transient session** for each request. This prevents session state leaks that could expose other users' data if the Sure instance is using impersonation features.

Each MCP request:
1. Authenticates the token
2. Loads the authorized Sure user
3. Creates a temporary session scoped to that user
4. Executes the tool call
5. Discards the session

This ensures the AI assistant can only access data for the intended user.

### Pipelock Security Scanning

For production deployments, we recommend using [Pipelock](https://github.com/pipelab-org/pipelock) to scan MCP traffic for security threats.

Pipelock provides:
- **DLP scanning**: Detects secrets being exfiltrated through tool calls
- **Prompt injection detection**: Identifies attempts to manipulate the AI
- **Tool poisoning detection**: Prevents malicious tool call sequences
- **Policy enforcement**: Block or warn on suspicious patterns
- **Signed receipts**: Produces verifiable evidence for mediated MCP decisions when the flight recorder is configured with storage and a signing key

See the [Pipelock documentation](pipelock.md) and the example configuration in `compose.example.ai.yml` for setup instructions.

### Network Security

The `/mcp` endpoint is exposed on the same port as the web UI (default 3000). For hardened deployments:

**Docker Compose:**
- The MCP endpoint is protected by the `MCP_API_TOKEN` but is reachable on port 3000
- For additional security, use Pipelock's MCP reverse proxy (port 8889) which adds scanning
- See `compose.example.ai.yml` for a Pipelock configuration

**Kubernetes:**
- Use NetworkPolicies to restrict access to the MCP endpoint
- Route external agents through Pipelock's MCP reverse proxy
- See the [Helm chart documentation](../../charts/sure/README.md) for Pipelock ingress setup

## Production Deployment

For a production-ready setup with security scanning:

1. **Download the example configuration:**

   ```bash
   curl -o compose.ai.yml https://raw.githubusercontent.com/we-promise/sure/main/compose.example.ai.yml
   curl -o pipelock.example.yaml https://raw.githubusercontent.com/we-promise/sure/main/pipelock.example.yaml
   ```

2. **Set a secret key and your MCP credentials in `.env`:**

   The stack will not start without a `SECRET_KEY_BASE`. On a new install, set one as described in [Configure your environment](docker.md#step-3-required-configure-your-environment). An existing install keeps the key it already runs with; see [Upgrading an install that is already running](docker.md#upgrading-an-install-that-is-already-running-keep-your-secret_key_base). Then add your MCP credentials:

   ```bash
   MCP_API_TOKEN=your-secret-token
   MCP_USER_EMAIL=user@example.com
   ```

3. **Start the stack:**

   ```bash
   docker compose -f compose.ai.yml up -d
   ```

4. **Connect your AI assistant to the Pipelock MCP proxy:**

   ```
   http://your-server:8889
   ```

The Pipelock proxy (port 8889) scans all MCP traffic before forwarding to Sure's `/mcp` endpoint.

## Connecting AI Assistants

### Claude.ai

Sure's Settings UI is already geared toward Claude.ai OAuth integrations:

1. Open **Settings -> Integrations** in Claude.ai
2. Click **Add integration**
3. Paste your Sure MCP URL
4. Claude redirects you to Sure to sign in and authorize access

If you are using Pipelock, use the reverse-proxy URL on port `8889`. Otherwise use the app URL ending in `/mcp`.

### Claude Desktop

If your Claude Desktop build expects a raw MCP endpoint instead of an OAuth integration flow, point it at:

- `http://your-server:8889` when using Pipelock, or
- `http://your-server:3000/mcp` for direct access

Use either the client's OAuth support or a bearer token, depending on what that build supports.

### Cursor and other native MCP clients

Desktop MCP clients such as Cursor and VS Code authenticate with OAuth Dynamic Client Registration (`POST /register`) and then open a browser for consent. Native clients register a private-use redirect URI rather than an `https://` callback, for example:

- Cursor desktop: `cursor://anysphere.cursor-mcp/oauth/callback`
- Newer Cursor IDE/CLI builds: `http://localhost:8787/callback`
- Cursor web: `https://www.cursor.com/agents/mcp/oauth/callback`
- VS Code extensions: `vscode://...`

Sure accepts those native-app URI schemes, loopback `http://` callbacks, and `https://` callbacks. After you authorize in the browser, the client exchanges the authorization code (PKCE) for a bearer token and calls `/mcp`.

If OAuth is inconvenient (CI, scripts, or a client that cannot complete the browser flow), use the static `MCP_API_TOKEN` bearer token instead.

### Custom Agents

Any AI agent that supports JSON-RPC 2.0 can connect to the MCP endpoint. The agent should:

1. Send a POST request to `/mcp`
2. Include the `Authorization: Bearer <token>` header
3. Use the JSON-RPC 2.0 format for requests
4. Handle the protocol methods: `initialize`, `tools/list`, `tools/call`

### Using MCP without the in-app chat

MCP does not depend on the in-app assistant. To use only your own agent, set the assistant type to **None in app (connect your own agent via MCP)** in **Settings -> Self-Hosting**, or set `ASSISTANT_TYPE=mcp_only` for the whole instance. The chat sidebar and its entry points disappear; `/mcp`, OAuth, and **Settings -> MCP** keep working.

## Troubleshooting

### "unauthorized" error

**Symptom:** Requests return HTTP 401 with "unauthorized"

**Fix:** Verify one of these is true:

- The OAuth flow completed successfully and the client is sending the issued bearer token
- The static token matches `MCP_API_TOKEN`
- If you are using the static-token flow, `MCP_USER_EMAIL` matches an existing, active Sure user

### Static token works, but the user still gets rejected

**Symptom:** Requests return HTTP 401 even though the bearer token matches `MCP_API_TOKEN`

**Fix:** The `MCP_USER_EMAIL` probably does not match an existing, active user. Check that:
- The email is correct
- The user exists in the database
- The user is active (deactivated users are rejected)
- There are no typos or extra spaces

### Pipelock connection refused

**Symptom:** AI assistant cannot connect to Pipelock's MCP proxy (port 8889)

**Fix:**
1. Verify Pipelock is running: `docker compose ps pipelock`
2. Check Pipelock health: `docker compose exec pipelock /pipelock healthcheck --addr 127.0.0.1:8888`
3. Verify the port is exposed in your `compose.yml`

## See Also

- [External AI Assistant Configuration](ai.md#external-ai-assistant) - Configure Sure's chat to use an external agent
- [Pipelock Security Proxy](pipelock.md) - Set up security scanning for MCP traffic
- [Model Context Protocol Specification](https://modelcontextprotocol.io/) - Official MCP documentation
