# ARO-0008: I/O Services

* Proposal: ARO-0008
* Author: ARO Language Team
* Status: **Implemented**
* Requires: ARO-0001, ARO-0004, ARO-0005

## Abstract

This proposal defines ARO's input/output services: the System Objects protocol for reading and writing, HTTP server and client capabilities, file system operations, file monitoring, and socket communication. These services enable ARO applications to interact with the external world through a consistent source/sink pattern.

## Introduction

ARO applications communicate with the outside world through I/O services. This proposal establishes:

1. **System Objects Protocol**: A unified interface for sources (readable) and sinks (writable)
2. **HTTP Server**: Contract-first HTTP APIs via OpenAPI
3. **HTTP Client**: Outgoing HTTP requests to external services
4. **File System**: Reading, writing, and managing files with format-aware I/O
5. **File Monitoring**: Real-time file system change detection
6. **Socket Communication**: TCP server and client capabilities

### I/O Service Architecture

```
+------------------------------------------------------------------+
|                        ARO Application                            |
+------------------------------------------------------------------+
                               |
           +-------------------+-------------------+
           |                   |                   |
           v                   v                   v
+------------------+  +------------------+  +------------------+
|  System Objects  |  |   HTTP Services  |  | Socket Services  |
|                  |  |                  |  |                  |
|  - console       |  |  - Server        |  |  - Server        |
|  - stderr        |  |  - Client        |  |  - Client        |
|  - stdin         |  |                  |  |                  |
|  - file          |  +------------------+  +------------------+
|  - env           |           |                   |
+------------------+           v                   v
        |           +------------------+  +------------------+
        |           |   EventBus       |  |   EventBus       |
        v           |   (HTTP events)  |  |   (Socket events)|
+------------------++------------------+  +------------------+
|  File System     |
|                  |
|  - Read/Write    |
|  - Monitor       |
|  - Operations    |
+------------------+
```

---

## 1. System Objects Protocol

System objects provide a unified interface for ARO's built-in I/O targets. Objects are classified as **sources** (readable), **sinks** (writable), or **bidirectional**.

### 1.1 Object Categories

| Identifier | Type | Capabilities | Description |
|------------|------|--------------|-------------|
| `console` | Static | Sink | Standard output stream |
| `stderr` | Static | Sink | Standard error stream |
| `stdin` | Static | Source | Standard input stream |
| `env` | Static | Source | Environment variables |
| `file` | Dynamic | Both | File I/O (path in qualifier) |
| `request` | Context | Source | HTTP request (in HTTP handlers) |
| `pathParameters` | Context | Source | URL path parameters |
| `queryParameters` | Context | Source | URL query parameters |
| `headers` | Context | Source | HTTP headers |
| `body` | Context | Source | Request body |
| `connection` | Context | Both | Socket connection |
| `event` | Context | Source | Event payload |

### 1.2 Source and Sink Semantics

```
SOURCES (read FROM)                    SINKS (write TO)
+-------------------+                  +-------------------+
|                   |                  |                   |
|  stdin            |                  |  console          |
|  env              |   Readable       |  stderr           |   Writable
|  request          |      |           |                   |      |
|  pathParameters   |      |           +-------------------+      |
|  queryParameters  |      |                                      |
|  headers          |      |           BIDIRECTIONAL               |
|  body             |      |           +-------------------+       |
|  event            |      |           |                   |       |
|                   |      +---------> |  file             | <-----+
+-------------------+                  |  connection       |
                                       |                   |
                                       +-------------------+
```

### 1.3 Sink Syntax

For sink operations, the data comes first, followed by the destination:

```aro
(* Log to console - data "to" destination *)
Log "Starting server..." to the <console>.
Log "Error occurred" to the <stderr>.

(* Log variable to console *)
Log <message> to the <console>.

(* Write to file *)
Write <data> to the <file: "./output.json">.
Write { name: "Alice", age: 30 } to the <file: "./user.yaml">.

(* Send to socket *)
Send <message> to the <connection>.
Send "PONG" to the <connection>.
```

### 1.4 Source Syntax

For source operations, the result variable is bound from the source:

```aro
(* Read from file *)
Read the <config> from the <file: "./config.yaml">.

(* Extract from HTTP request context *)
Extract the <id> from the <pathParameters: id>.
Extract the <data> from the <body>.
Extract the <auth> from the <headers: Authorization>.

(* Get from environment *)
Get the <api-key> from the <env: "API_KEY">.

(* Read from stdin *)
Read the <input> from the <stdin>.
```

### 1.5 Built-in Object Behaviors

#### Console and Stderr

Write-only streams for output. The console object supports qualifier-based stream selection:

```aro
(* stdout (default) *)
Log "Application starting..." to the <console>.

(* stdout (explicit) *)
Log "Processing data..." to the <console: output>.

(* stderr for errors/warnings *)
Log "Warning: deprecated feature used" to the <console: error>.

(* Backward compatibility - direct stderr object still works *)
Log "Error message" to the <stderr>.
```

**Use cases for stderr:**
- Error messages that should be captured separately
- Warnings and diagnostic output
- Progress indicators that shouldn't pollute stdout data
- Logging in data pipeline applications where stdout contains actual data

**Stream redirection examples:**

```bash
# Separate streams
aro run ./MyApp 1> output.dat 2> errors.log

# Combine streams
aro run ./MyApp 2>&1 | tee combined.log

# Discard errors
aro run ./MyApp 2> /dev/null
```

#### Environment Variables

Read-only access to process environment:

```aro
(* Get specific variable *)
Get the <api-key> from the <env: "API_KEY">.
Get the <port> from the <env: "PORT">.

(* Supply a value for the case where it is not set *)
Get the <timeout> from the <env: "TIMEOUT"> default "30".

(* Get all environment variables *)
Get the <all-env> from the <env>.
```

An **unset** variable binds the empty string, and `default` supplies a value
instead. A variable set to the empty string (`PORT=`) is a value somebody wrote
and wins over the default — the same rule the `default` operator follows for
`false`, `0` and `""` (ARO-0001, GitLab #547). Without the clause the empty
string still stands, so this changes nothing about programs that do not use it.

The clause reads the same on `<parameter: NAME>` (ARO-0047), where an absent
parameter would otherwise fail the statement rather than bind an empty value.

Before the clause existed, every reader of an optional variable wrote
`when <x> == ""` — the condition in the wrong place, repeated once per reader
(GitLab #830).

#### File Object

Dynamic object created with path qualifier (covered in detail in Section 4):

```aro
(* Read with format detection *)
Read the <config> from the <file: "./config.yaml">.

(* Write with format serialization *)
Write <data> to the <file: "./output.json">.
```

---

## 2. HTTP Server

ARO uses **contract-first** HTTP API development. Routes are defined in an OpenAPI specification; without one no server is possible, and with one `Application-Start` still has to start it (§2.4).

### 2.1 Contract-First Architecture

```
+------------------+     +------------------+     +------------------+
|   openapi.yaml   | --> |   Application    | --> |   HTTP Server    |
|                  |     |   Loader         |     |   (SwiftNIO)     |
|   paths:         |     |                  |     |                  |
|     /users:      |     |   - Load spec    |     |   - Listen 8080  |
|       get:       |     |   - Match ops    |     |   - Route events |
|         opId:    |     |   - Validate     |     |   - Publish to   |
|         listUsers|     |                  |     |     EventBus     |
+------------------+     +------------------+     +------------------+
                                   |
                                   v
                         +------------------+
                         |   Feature Sets   |
                         |                  |
                         |  (listUsers)     |
                         |  (createUser)    |
                         |  (getUser)       |
                         +------------------+
```

### 2.2 OpenAPI Contract

Routes are defined in `openapi.yaml` (or `.yml`/`.json`), not in ARO code:

```yaml
# openapi.yaml
openapi: 3.0.3
info:
  title: User API
  version: 1.0.0

paths:
  /users:
    get:
      operationId: listUsers
      summary: List all users
      responses:
        '200':
          description: Success
    post:
      operationId: createUser
      summary: Create a user
      requestBody:
        required: true
        content:
          application/json:
            schema:
              $ref: '#/components/schemas/CreateUserRequest'
      responses:
        '201':
          description: Created

  /users/{id}:
    get:
      operationId: getUser
      summary: Get user by ID
      parameters:
        - name: id
          in: path
          required: true
          schema:
            type: string
      responses:
        '200':
          description: Success
```

### 2.2.1 Request Bodies

A request body reaches a feature set as `<request: body>` (also bound as
`<body>`). What happens to it depends on what the feature set does with it,
and on nothing the program has to declare (ARO-0090):

```aro
(* Moves it: streams from the socket to the file. Any size. *)
(uploadDocument: Files API) {
    Extract the <name> from the <pathParameters: name>.
    Extract the <upload> from the <request: body>.
    Write the <upload> to the <file: name>.
    Return a <Created: status> with <name>.
}

(* Reads it: the body becomes a value, bounded by the route's limit. *)
(createNote: Notes API) {
    Extract the <note> from the <request: body>.
    Extract the <text> from the <note: text>.
    Return a <Created: status> with <text>.
}
```

The limit is declared with the route, and defaults to 1 MB:

```yaml
paths:
  /notes:
    post:
      operationId: createNote
      x-aro-max-body: 256KB
```

A body over the limit is answered with `413` before it is read. A route that
only moves its body has no limit, because nothing accumulates. `aro check`
reports which routes are which. See ARO-0090 for the full rules.

### 2.3 Feature Set Naming

Feature sets **must be named after the `operationId`** from the OpenAPI spec:

```aro
(* Feature set name = operationId from openapi.yaml *)

(listUsers: User API) {
    Retrieve the <users> from the <user-repository>.
    Return an <OK: status> with <users>.
}

(createUser: User API) {
    Extract the <data> from the <body>.
    Validate the <data> for the <user-schema>.
    Create the <user> with <data>.
    Store the <user> into the <user-repository>.
    Return a <Created: status> with <user>.
}

(getUser: User API) {
    Extract the <id> from the <pathParameters: id>.
    Retrieve the <user> from the <user-repository> where id = <id>.
    Return an <OK: status> with <user>.
}
```

### 2.4 Server Startup

The contract decides *whether* a server is possible and on *which* port; the
`Start` statement decides whether it runs. Both are required:

1. An `openapi.yaml` (or `.yml`/`.json`) file exists in the application
   directory, with at least one route, and feature sets named after the
   `operationId`s — otherwise no server is possible at all, and no port is
   opened;
2. `Application-Start` contains `Start the <http-server> with <contract>.`

**An explicit `Start` is required.** `Application.registerDefaultServices`
only *registers* the HTTP service (`Application.swift:133`); the only callers of
`start(port:)` are `StartAction` (`ServerActions.swift:145`) and its C bridge
(`HTTPServerBridge.swift:65`). The contract supplies the port as the fourth
priority in `StartAction`'s resolution order, which is what "from openapi.yaml"
means. This section claimed no `Start` was needed until GitLab #831, while
ARO-0001, ARO-0005, ARO-0010 and every example in the repository start it
explicitly.

```aro
(Application-Start: User API) {
    Log "User API starting..." to the <console>.

    (* Routes and port come from openapi.yaml; the server still has to start *)
    Start the <http-server> with <contract>.

    (* Keep running to handle requests *)
    Keepalive the <application> for the <events>.

    Return an <OK: status> for the <startup>.
}
```

### 2.5 Request Data Access

Access request data via context objects:

| Object | Description |
|--------|-------------|
| `pathParameters` | Path parameters from URL (e.g., `/users/{id}`) |
| `pathParameters: {name}` | Individual path parameter |
| `queryParameters` | Query string parameters |
| `body` | Parsed request body (JSON) |
| `headers` | Request headers |

```aro
(getUser: User API) {
    (* Path parameter from /users/{id} *)
    Extract the <user-id> from the <pathParameters: id>.

    (* Query parameters *)
    Extract the <include-details> from the <queryParameters: details>.

    Retrieve the <user> from the <user-repository> where id = <user-id>.
    Return an <OK: status> with <user>.
}

(createUser: User API) {
    (* Request body parsed as JSON *)
    Extract the <data> from the <body>.
    Extract the <name> from the <data: name>.
    Extract the <email> from the <data: email>.

    Create the <user> with <data>.
    Return a <Created: status> with <user>.
}
```

### 2.6 Response Building

Return responses with standard HTTP status codes:

```aro
(* Success responses *)
Return an <OK: status> with <data>.           (* 200 *)
Return a <Created: status> with <resource>.   (* 201 *)
Return a <NoContent: status> for the <action>.(* 204 *)

(* Error responses *)
Return a <BadRequest: status> with <errors>.  (* 400 *)
Return a <NotFound: status> for the <resource>.(* 404 *)
Return a <Forbidden: status> for the <access>.(* 403 *)
```

### 2.7 Server Behavior

**Without OpenAPI Contract:**
```
$ aro run ./MyApp
No openapi.yaml found - HTTP server disabled
Application running (no HTTP routes available)
```

**With OpenAPI Contract:**
```
$ aro run ./MyApp
Loading openapi.yaml...
Validating contract against feature sets...
  + listUsers -> GET /users
  + createUser -> POST /users
  + getUser -> GET /users/{id}
HTTP Server started on port 8080
```

**Missing Feature Sets:**
```
Error: Missing ARO feature set handlers for the following operations:
  - GET /users requires feature set named 'listUsers'
  - POST /users requires feature set named 'createUser'

Create feature sets with names matching the operationIds in your OpenAPI contract.
```

### 2.8 Webhooks and Callbacks (GitLab #187)

ARO parses OpenAPI's webhook and callback constructs and routes **incoming
webhooks** to feature sets.

#### Incoming webhooks (OpenAPI 3.1 `webhooks`)

The top-level `webhooks` map declares endpoints that *external systems* call
into your application (e.g. a payment provider notifying you of an event). Each
entry is a Path Item, keyed by a webhook name:

```yaml
openapi: 3.1.0
webhooks:
  newOrder:
    post:
      requestBody:
        content:
          application/json:
            schema: { type: object }
      responses:
        '200': { description: acknowledged }
```

**Webhook naming convention:** the webhook map key is both the request path and
the feature-set name. `newOrder` above routes `POST /newOrder` to the feature
set named `newOrder`. When the operation carries an explicit `operationId`,
that name is used instead (letting you decouple the handler name from the
webhook name) — mirroring the `operationId` convention used for `paths`.

```aro
(* Feature set name = webhook name (or its operationId, if present) *)
(newOrder: Order Webhooks) {
    Extract the <order> from the <body>.
    Store the <order> into the <order-repository>.
    Return an <OK: status> for the <webhook>.
}
```

Unlike `paths`, webhook operations **do not require** an `operationId`; the
webhook name supplies the handler name.

#### Outgoing callbacks (OpenAPI 3.0+ `Operation.callbacks`)

An `Operation.callbacks` map declares out-of-band requests the server makes
*back to the caller* after handling a request. Callback Objects are keyed by a
**runtime expression** that computes the target URL:

```yaml
paths:
  /subscribe:
    post:
      operationId: subscribe
      callbacks:
        onEvent:
          '{$request.body#/callbackUrl}':
            post:
              requestBody:
                content:
                  application/json:
                    schema: { type: object }
              responses:
                '200': { description: ack }
```

ARO **parses** callback definitions into the OpenAPI model and provides a
**callback dispatcher** that resolves each callback's URL from the triggering
request (via the runtime-expression evaluator below) and fires the out-of-band
request through the standard ARO HTTP client. Dispatch is a two-step,
independently testable process:

1. **Plan** — a pure resolution step that turns an operation's Callback Objects
   into a deterministic list of `(callback name, expression, HTTP method,
   resolved URL)` entries. A callback whose expression cannot be resolved is
   reported with a diagnostic rather than aborting the batch, so one bad URL
   never blocks the others (ARO's "happy case" philosophy).
2. **Dispatch** — sends each planned request through a `CallbackHTTPInvoker`
   seam. The production seam is the ARO HTTP client; tests inject a recording
   mock so firing is verified without a live network.

Outbound firing is **opt-in**: the HTTP request path only dispatches callbacks
when a runtime injects a callback invoker into the OpenAPI handler. Left unset
(the default), callbacks are parsed and inspectable on the model but never
fired, so the request path performs no implicit network side effects. When
enabled, callbacks for a matched operation are dispatched fire-and-forget after
the operation event is published, forwarding the triggering request body as the
callback payload by default.

**Supported runtime-expression subset.** ARO does not implement the full
OpenAPI runtime-expression grammar. The evaluator resolves this common subset,
used to build a callback URL from the triggering request:

| Expression                    | Resolves to                                 |
|-------------------------------|---------------------------------------------|
| `$url`                        | the request URL (path + query)              |
| `$method`                     | the request HTTP method                     |
| `$request.query.<name>`       | a query parameter value                     |
| `$request.header.<name>`      | a request header value (case-insensitive)   |
| `$request.path.<name>`        | a path parameter value                      |
| `$request.body#/<json-ptr>`   | a JSON-pointer (RFC 6901) lookup into body  |
| `$request.body`               | the whole request body                      |

Expressions may be embedded in a template with literal text, e.g.
`https://{$request.header.host}/cb`. Anything outside this table (for example
`$response.*` or `$statusCode`) is reported as unsupported rather than silently
producing an empty value.

---

## 3. HTTP Client

The HTTP client enables outgoing requests to external services.

### 3.1 GET Requests

Use `<Request>` with `from` preposition:

```aro
(* GET request *)
Request the <response> from the <url>.

(* With variable URL *)
Create the <api-url> with "https://api.example.com/users".
Request the <users> from the <api-url>.
```

### 3.2 POST Requests

Use `<Request>` with `to` preposition:

```aro
(* POST request - body from context *)
Request the <result> to the <url> with <data>.

(* POST with JSON body *)
Create the <user-data> with { name: "Alice", email: "alice@example.com" }.
Request the <created-user> to the <api-url> with <user-data>.
```

### 3.3 Other HTTP Methods

Use `<Request>` with `via` preposition and method specifier:

```aro
(* PUT request *)
Request the <result> via PUT the <url> with <data>.

(* DELETE request *)
Request the <result> via DELETE the <url>.

(* PATCH request *)
Request the <result> via PATCH the <url> with <partial-data>.
```

### 3.4 Config Object Syntax

Use `with { ... }` to specify custom headers, method, body, and timeout:

```aro
(* POST with custom headers *)
Request the <response> from the <api-url> with {
    method: "POST",
    headers: { "Content-Type": "application/json", "Authorization": "Bearer token" },
    body: <data>,
    timeout: 60
}.

(* GET with authorization header *)
Request the <protected-data> from the <api-url> with {
    headers: { "Authorization": "Bearer my-token" }
}.

(* POST with custom timeout *)
Request the <result> from the <api-url> with {
    method: "POST",
    body: { name: "Alice", email: "alice@example.com" },
    timeout: 120
}.
```

**Config Options:**

| Option | Type | Description |
|--------|------|-------------|
| `method` | String | HTTP method: GET, POST, PUT, DELETE, PATCH |
| `headers` | Map | Custom HTTP headers |
| `body` | String/Map | Request body (auto-serialized to JSON if map) |
| `timeout` | Number | Request timeout in seconds (default: 30) |

### 3.5 Response Data

The `<Request>` action automatically:
- Parses JSON responses into ARO maps/lists
- Returns raw string for non-JSON responses
- Binds response metadata to result variables

**Response Variables:**

| Variable | Description |
|----------|-------------|
| `result` | Parsed response body (JSON as map/list, or string) |
| `result.statusCode` | HTTP status code (e.g., 200, 404) |
| `result.headers` | Response headers as map |
| `result.isSuccess` | Boolean: true if status 200-299 |

```aro
Request the <response> from "https://api.example.com/users".
Extract the <status> from the <response: statusCode>.
Extract the <users> from the <response>.
```

### 3.6 HTTP Client Example

```aro
(Fetch Weather: External API) {
    Create the <api-url> with "https://api.open-meteo.com/v1/forecast?latitude=52.52&longitude=13.41&current_weather=true".
    Request the <weather> from the <api-url>.
    Extract the <temperature> from the <weather: current_weather temp>.
    Return an <OK: status> with <temperature>.
}

(Create External User: User API) {
    Extract the <user-data> from the <body>.
    Request the <created> to "https://external-api.com/users" with <user-data>.
    Return a <Created: status> with <created>.
}
```

### 3.7 Reachability Probes

`<Request>` has two very different failure modes: a reachable target
that answers with any HTTP status populates the response (happy
path), while an unreachable target (DNS failure, connection refused,
TLS error, timeout) halts the program per the error philosophy
(ARO-0006). That is correct for code that depends on the target —
but it makes "check whether this target is reachable at all" (uptime
monitors, health-checks before fail-over) impossible to express
without losing happy-path semantics elsewhere.

The `<Probe>` action carries that intent in the verb: its stated job
is to check reachability, so the unreachable answer IS the success
answer. `Probe` never throws on connect failure.

```aro
Probe the <reachability> from <target>.
Extract the <reachable> from the <reachability: reachable>.
Extract the <status> from the <reachability: status>.   (* absent if unreachable *)
Extract the <latency> from the <reachability: latency>. (* absent if unreachable *)
```

**Result Envelope:**

| Field | Type | Description |
|-------|------|-------------|
| `target` | String | The probed URL |
| `reachable` | Boolean | `true` if the target answered — any HTTP status counts |
| `status` | Number | HTTP status code; absent when unreachable |
| `latency` | Number | Round-trip time in milliseconds; absent when unreachable |
| `reason` | String | Failure description; absent when reachable |

**Timeout:** probes default to an aggressive 2-second timeout — the
use cases are health-checks and monitors, not data fetches. Override
via the config object:

```aro
Probe the <reachability> from <target> with { timeout: 5 }.
```

A malformed URL (no `http://` / `https://` prefix) still halts —
that is a programming error, not an unreachable target.

**Division of labour:**

- `Request` means "I depend on this target — halt if it's gone."
- `Probe` means "reachability is the question — never halt."

A reviewer scanning for code that doesn't halt on an unreachable
host greps for `Probe` and is done.

```aro
(Check Upstream: Health Monitor) {
    Probe the <reachability> from "https://api.example.com/health".
    Extract the <reachable> from the <reachability: reachable>.
    When <reachable> is false: Emit an <UpstreamDown: event> with <reachability>.
    Return an <OK: status> with <reachability>.
}
```

---

## 4. File System

ARO provides comprehensive file system operations with automatic format detection based on file extensions.

### 4.1 Basic File Operations

#### Reading Files

```aro
(* Read file contents *)
Read the <contents> from the <file: "./config.json">.

(* With path variable *)
Create the <config-path> with "./config.json".
Read the <config> from the <file: config-path>.
```

#### Writing Files

```aro
(* Write content to file *)
Write <content> to the <file: "./output.txt">.

(* Append to file *)
Append <log-entry> to the <file: "./logs/app.log">.
```

### 4.2 Format-Aware I/O

ARO automatically detects file format from the extension and serializes/deserializes accordingly:

```
+----------+     +------------------+     +------------+
|  Object  | --> | Format Detector  | --> | Serializer | --> File
+----------+     | (by extension)   |     +------------+
                 +------------------+

        +------------------+     +--------------+     +----------+
File -> | Format Detector  | --> | Deserializer | --> |  Object  |
        | (by extension)   |     +--------------+     +----------+
        +------------------+
```

#### Supported Formats

| Extension | Format | Description |
|-----------|--------|-------------|
| `.json` | JSON | JavaScript Object Notation |
| `.jsonl`, `.ndjson` | JSON Lines | Newline-delimited JSON |
| `.yaml`, `.yml` | YAML | YAML Ain't Markup Language |
| `.xml` | XML | Extensible Markup Language |
| `.toml` | TOML | Tom's Obvious Minimal Language |
| `.csv` | CSV | Comma-Separated Values |
| `.tsv` | TSV | Tab-Separated Values |
| `.md` | Markdown | Write: markdown tables. **Read: plain String** |
| `.html` | HTML | Write: HTML table elements. **Read: plain String** |
| `.txt` | Plain Text | **Plain String, both directions** |
| `.sql` | SQL | Write: INSERT statements. **Read: plain String** |
| `.log` | Log | Write: date-prefixed entries. **Read: plain String** |
| `.env` | Environment | KEY=VALUE, both directions |
| (unknown) | Binary | Default for unknown extensions |

**Reading is not the inverse of writing for the text formats.**
`FormatDeserializer` (`FileSystem/FormatDeserializer.swift:47`) returns the file
contents unchanged for `.txt`, `.markdown`, `.html`, `.sql`, `.log` and
`.binary`; there is no markdown-table parser and no SQL-INSERT parser anywhere in
`Sources/`. `.env` is the only key=value reader. `.txt` was parsed as a
properties file once and deliberately stopped being (GitLab #468): "`.env` is the
format that means key=value; `.txt` means text." ARO-0040 §2.3 has always said
this; this table implied round-tripping until GitLab #831.

#### Format Examples

**JSON (.json):**
```aro
Write <users> to the <file: "./data/users.json">.
```
Output:
```json
[
  {"id": 1, "name": "Alice"},
  {"id": 2, "name": "Bob"}
]
```

**YAML (.yaml):**
```aro
Write <config> to the <file: "./settings.yaml">.
```
Output:
```yaml
id: 1
name: Alice
```

**CSV (.csv):**
```aro
Write <records> to the <file: "./report.csv">.
```
Output:
```csv
id,name
1,Alice
2,Bob
```

**JSON Lines (.jsonl):**
```aro
Write <logs> to the <file: "./events.jsonl">.
```
Output:
```
{"id":1,"name":"Alice"}
{"id":2,"name":"Bob"}
```

#### CSV/TSV Options

```aro
(* Custom delimiter *)
Write <data> to the <file: "./export.csv"> with { delimiter: ";" }.

(* Without header row *)
Write <data> to the <file: "./export.csv"> with { header: false }.

(* Reading with options *)
Read the <data> from the <file: "./import.csv"> with { delimiter: ";", header: false }.
```

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `delimiter` | String | `,` (CSV) / `\t` (TSV) | Field separator |
| `header` | Boolean | `true` | Include/expect header row |
| `quote` | String | `"` | Quote character |
| `encoding` | String | `UTF-8` | Text encoding |

#### Raw String Override

Bypass format detection with `as String` qualifier:

```aro
(* Parse JSON to structured data *)
Read the <config> from the <file: "./settings.json">.

(* Read raw JSON as string - no parsing *)
Read the <raw-json: as String> from the <file: "./settings.json">.
```

### 4.3 Directory Operations

#### List Directory Contents

```aro
(* List all entries *)
List the <entries> from the <directory: "./uploads">.

(* List with glob pattern *)
List the <aro-files> from the <directory: "./src"> matching "*.aro".

(* List recursively *)
List the <all-files> from the <directory: "./project"> recursively.

(* Combine pattern and recursive *)
List the <sources> from the <directory: "./src"> matching "*.swift" recursively.
```

Entry structure:
```
{
    name: "filename.txt",
    path: "/full/path/to/filename.txt",
    isFile: true,
    isDirectory: false,
    size: 1024,
    modified: "2024-12-27T14:22:00Z"
}
```

#### File/Directory Metadata

```aro
(* Get file info *)
Stat the <info> for the <file: "./document.pdf">.

(* Access metadata *)
Log <info: size> to the <console>.
Log <info: modified> to the <console>.
```

Metadata structure:
```
{
    name: "filename.txt",
    path: "/full/path/to/filename.txt",
    size: 1024,
    isFile: true,
    isDirectory: false,
    created: "2024-01-15T10:30:00Z",
    modified: "2024-12-27T14:22:00Z",
    accessed: "2024-12-27T15:00:00Z",
    permissions: "rw-r--r--"
}
```

#### Existence Check

```aro
(* Check file existence *)
Exists the <found> for the <file: "./config.json">.

(* Check directory existence *)
Exists the <dir-exists> for the <directory: "./output">.
```

#### Create Directory

```aro
(* Create a directory (including intermediates) *)
Make the <directory> at the <path: "./output/reports/2024">.

(* Create or touch a file *)
<Touch> the <file> at the <path: "./logs/app.log">.

(* Check and create *)
Exists the <exists> for the <directory: "./cache">.
Make the <cache-dir> at the <path: "./cache"> when <exists> is false.
```

#### Copy and Move

```aro
(* Copy a file *)
Copy the <file: "./template.txt"> to the <destination: "./copy.txt">.

(* Copy a directory recursively *)
Copy the <directory: "./src"> to the <destination: "./backup/src">.

(* Move/rename a file *)
Move the <file: "./draft.txt"> to the <destination: "./final.txt">.

(* Move to different directory *)
Move the <file: "./inbox/report.pdf"> to the <destination: "./archive/report.pdf">.
```

### 4.4 Path Handling

ARO normalizes paths for cross-platform compatibility:

| Aspect | Behavior |
|--------|----------|
| Separator | Always use `/` in ARO code |
| Translation | Converted to `\` on Windows automatically |
| Relative paths | Resolved from working directory |
| Absolute paths | Preserved as-is |

---

## 5. File Monitoring

ARO provides real-time file system change detection through the file monitor,
which is started like any other service.

### 5.1 Starting the File Monitor

```aro
(* Watch a directory for changes *)
Start the <file-monitor> with "./watched".

(* Watch the current directory *)
Start the <file-monitor> with ".".
```

**There is no `Watch` action.** `watch` appears in the parser's verb catalog and
in the C bridge, but no `ActionImplementation` declares it, so
`ActionRegistry` throws `unknownAction("watch")` at run time — as it does for
`monitor` and `observe`, which `ActionRunner` maps onto the same missing verb.
`StartAction` handles `file-monitor`, `filemonitor` and `watcher`
(`ServerActions.swift:43`) and takes only `with`. This section spelled every
example `Watch the <file-monitor> for the <directory> with …` until GitLab #831,
which is three errors in one line: the verb, the object clause and the
preposition.

**Behavior:**
- Watches the specified directory recursively
- Emits events when file content changes (create, modify, delete)
- Runs asynchronously - does not block execution
- Continues monitoring until application shutdown

### 5.2 File Event Types

| Event | Trigger | Data |
|-------|---------|------|
| `FileCreatedEvent` | New file created | `path` - file path |
| `FileModifiedEvent` | File content changed | `path` - file path |
| `FileDeletedEvent` | File removed | `path` - file path |

Every file event's payload also carries `kind` — `"created"`, `"modified"` or
`"deleted"` — so one handler can serve all three. The payload is the same in
both execution modes: `{ path, kind }`.

### 5.2a How Many Events a Change Produces

**One `Write` produces exactly one file event, naming the file that was
written.** Its kind is `created` when the file did not exist before and
`modified` when it did. A handler subscribed to that kind runs once.

```
Write the <rows> to the <file: "./drop/harbor.csv">.   (* new file *)
  -> one event: kind "created",  path ".../drop/harbor.csv"

Write the <rows> to the <file: "./drop/harbor.csv">.   (* again *)
  -> one event: kind "modified", path ".../drop/harbor.csv"
```

This is a contract, not an accident of one platform, and it is what makes the
interpreter and a compiled binary agree (GitLab #914). Underneath, a write is
several operations: ARO's `Write` is atomic — it writes a temporary sibling
(`harbor.csv.sb-…` on macOS) and renames it over the destination — and every
platform reports that differently:

```
FSEvents:  harbor.csv.sb-1a2b3c4d-XyZ123   created
           harbor.csv                      renamed
inotify:   .dat.nosync1.U9dW1o             CREATE, MODIFY, MOVED_FROM
           harbor.csv                      MOVED_TO
```

Before GitLab #914 each raw event became a handler run, so one `Write` ran a
handler twice, and the first run was handed the temporary path — already
renamed away by the time the handler could read it.

The runtime now **coalesces**. Raw events only nominate paths. Once the
watched directory has been quiet for 300 ms (at most 2 s under constant
churn), each nominated path is classified from the file system's state, never
from the platform's flags:

```
+--------------------------+-----------------+-------------------------+
| Known to the watcher     | Exists now      | Reported as             |
+--------------------------+-----------------+-------------------------+
| yes                      | yes             | modified                |
| no                       | yes             | created                 |
| yes                      | no              | deleted                 |
| no                       | no              | see below               |
+--------------------------+-----------------+-------------------------+
```

"Known" means the file existed when the watch started (the watcher lists the
directory first; the contents of hidden directories such as `.git` and
`.build` are skipped) or has been reported since.

A path that appeared and vanished inside one window — the last row — is an
atomic write's temporary when its name says so, or when a sibling in the same
directory changed in the same window, which is what a rename into place looks
like. It is dropped: the sibling's event is the one that names the real file.
Any other short-lived file is reported as `created` then `deleted`, so it is
not lost.

Consequences a program can rely on:

- **The path in the event exists** when the handler starts, for `created` and
  `modified` — barring another process deleting it in the meantime.
- **A burst is one event.** A file appended to several times within the window
  is one `modified`.
- **Events arrive up to ~300 ms after the change** (plus the platform's own
  latency, about 0.5 s for FSEvents in a compiled binary). A program that
  writes a file and immediately checks whether its handler ran must wait.
- **A write by another process is not atomic.** A large file copied in by a
  tool that creates it and then grows it may still be growing when the
  quiet window ends; under continuous growth the event fires within 2 s
  regardless. If the producer can write to a temporary name and rename it
  into place — as ARO's own `Write` does — a `created` handler always sees the
  whole file.
- **The watched directory itself is not reported**, only what is inside it.

### 5.3 Event Handlers

Feature sets with business activity `File Event Handler` receive file events:

The **feature set name** selects the event: the runtime looks for `created`,
`modified` or `deleted` in it.

| Feature Set Name | Handles Event |
|------------------|---------------|
| `Handle File Created` | `FileCreatedEvent` |
| `Handle File Modified` | `FileModifiedEvent` |
| `Handle File Deleted` | `FileDeletedEvent` |
| `File Changed` — naming none of the three | **all three** |

A name that asks for none of them receives all three, and `<event: kind>` says
which one arrived:

```aro
(File Changed: File Event Handler) {
    Extract the <path> from the <event: path>.
    Extract the <kind> from the <event: kind>.
    Log "${<kind>}: ${<path>}" to the <console>.
    Return an <OK: status> for the <event>.
}
```

Such a handler used to subscribe to **nothing** — it compiled, `aro check`
reported no problem, and it never ran, with no output to say so
(GitLab #570, #571). The payload was also only `{ path }`, so a single handler
could not have told the three apart even if it had fired.

```aro
(Handle File Created: File Event Handler) {
    Extract the <path> from the <event: path>.
    Log "File created: " to the <console>.
    Log <path> to the <console>.
    Return an <OK: status> for the <event>.
}

(Handle File Modified: File Event Handler) {
    Extract the <path> from the <event: path>.
    Log "File modified: " to the <console>.
    Log <path> to the <console>.
    Return an <OK: status> for the <event>.
}

(Handle File Deleted: File Event Handler) {
    Extract the <path> from the <event: path>.
    Log "File deleted: " to the <console>.
    Log <path> to the <console>.
    Return an <OK: status> for the <event>.
}
```

### 5.4 Platform-Specific Implementation

| Platform | API | Characteristics |
|----------|-----|-----------------|
| macOS | FSEvents | Kernel-level, ~0.5s latency, recursive |
| Linux | inotify | Kernel-based, per-directory watches |
| Other | Polling | 1-second interval, higher CPU usage |

Every backend — the interpreter's FileMonitor and a compiled binary's FSEvents,
inotify and polling watchers — reports through the same coalescer (5.2a), so
the number of events and their kinds do not depend on the platform or the
execution mode.

### 5.5 Complete File Watcher Example

```aro
(Application-Start: File Watcher) {
    Log "Starting file watcher" to the <console>.

    (* Watch the current directory for changes *)
    Start the <file-monitor> with ".".

    Log "Watching for file changes... Press Ctrl+C to stop." to the <console>.

    (* Keep the application running until Ctrl+C *)
    Keepalive the <application> for the <events>.

    Return an <OK: status> for the <startup>.
}

(Handle File Created: File Event Handler) {
    Extract the <path> from the <event: path>.
    Log "[Created] " to the <console>.
    Log <path> to the <console>.
    Return an <OK: status> for the <event>.
}

(Handle File Modified: File Event Handler) {
    Extract the <path> from the <event: path>.
    Log "[Modified] " to the <console>.
    Log <path> to the <console>.
    Return an <OK: status> for the <event>.
}

(Handle File Deleted: File Event Handler) {
    Extract the <path> from the <event: path>.
    Log "[Deleted] " to the <console>.
    Log <path> to the <console>.
    Return an <OK: status> for the <event>.
}

(Application-End: Success) {
    Log "File watcher stopped." to the <console>.
    Return an <OK: status> for the <shutdown>.
}
```

---

## 6. Socket Communication

ARO provides TCP socket server and client capabilities for bidirectional real-time communication.

### 6.1 Socket Server

Start a TCP socket server using the `<Listen>` action:

```aro
(Application-Start: Echo Server) {
    Log "Starting socket server" to the <console>.
    Listen on port 9000 as <socket-server>.
    Keepalive the <application> for the <events>.
    Return an <OK: status> for the <startup>.
}
```

### 6.2 Socket Events

| Event | Trigger | Data |
|-------|---------|------|
| `ClientConnectedEvent` | Client connects | `connectionId`, `remoteAddress`, `localPort` |
| `DataReceivedEvent` | Data received | `connectionId`, `data` |
| `ClientDisconnectedEvent` | Client disconnects | `connectionId`, `reason` |

### 6.3 Socket Event Handlers

```aro
(Handle Client Connected: Socket Event Handler) {
    Extract the <client-id> from the <event: connectionId>.
    Extract the <remote-address> from the <event: remoteAddress>.
    Log "Client connected: " to the <console>.
    Log <remote-address> to the <console>.
    Return an <OK: status> for the <connection>.
}

(Handle Data Received: Socket Event Handler) {
    Extract the <data> from the <event: data>.
    Extract the <client> from the <event: connection>.

    (* Process received data *)
    Transform the <response> from the <data>.

    (* Send response back *)
    Send <response> to the <client>.

    Return an <OK: status> for the <event>.
}

(Handle Client Disconnected: Socket Event Handler) {
    Extract the <client-id> from the <event: connectionId>.
    Log "Client disconnected: " to the <console>.
    Log <client-id> to the <console>.
    Return an <OK: status> for the <event>.
}
```

### 6.4 Socket Client

Connect to external services:

```aro
(Connect to Service: Socket Client) {
    Connect to <host: "192.168.1.100"> on port 8080 as <service-connection>.
    Send <handshake-data> to the <service-connection>.
    Return an <OK: status> for the <connection>.
}
```

### 6.5 Socket Operations

```aro
(* Send data to a specific connection *)
Send <data> to the <connection>.

(* Send to all connected clients *)
Broadcast <message> to the <socket-server>.

(* Close a connection *)
Close the <connection>.
```

### 6.6 Complete Echo Server Example

```aro
(* Echo Socket Server - Bidirectional TCP communication *)

(Application-Start: Echo Socket) {
    Log "Starting echo socket on port 9000" to the <console>.
    Listen on port 9000 as <socket-server>.
    Log "Socket server listening on port 9000" to the <console>.
    Keepalive the <application> for the <events>.
    Return an <OK: status> for the <startup>.
}

(Handle Client Connected: Socket Event Handler) {
    Extract the <client-id> from the <event: connectionId>.
    Extract the <remote-address> from the <event: remoteAddress>.
    Log "Client connected" to the <console>.
    Return an <OK: status> for the <connection>.
}

(Handle Data Received: Socket Event Handler) {
    Extract the <data> from the <event: data>.
    Extract the <client> from the <event: connection>.

    (* Echo back the received data *)
    Send <data> to the <client>.

    Log "Echoed data back to client" to the <console>.
    Return an <OK: status> for the <event>.
}

(Handle Client Disconnected: Socket Event Handler) {
    Extract the <client-id> from the <event: connectionId>.
    Log "Client disconnected" to the <console>.
    Return an <OK: status> for the <event>.
}
```

---

## 7. Complete Examples

### 7.1 HTTP API with File Persistence

```aro
(* main.aro *)

(Application-Start: User Service) {
    Log "User Service starting..." to the <console>.
    Keepalive the <application> for the <events>.
    Return an <OK: status> for the <startup>.
}

(listUsers: User API) {
    Read the <users> from the <file: "./data/users.json">.
    Return an <OK: status> with <users>.
}

(createUser: User API) {
    Extract the <data> from the <body>.

    (* Load existing users *)
    Read the <users> from the <file: "./data/users.json">.

    (* Add new user *)
    Create the <user> with <data>.
    Append the <user> to the <users>.

    (* Save back to file *)
    Write <users> to the <file: "./data/users.json">.

    Return a <Created: status> with <user>.
}

(getUser: User API) {
    Extract the <id> from the <pathParameters: id>.
    Read the <users> from the <file: "./data/users.json">.
    Filter the <user> from <users> where <id> matches <id>.
    Return an <OK: status> with <user>.
}
```

### 7.2 File Processor with External API

```aro
(Application-Start: File Processor) {
    Log "Starting file processor" to the <console>.
    Start the <file-monitor> with "./inbox".
    Keepalive the <application> for the <events>.
    Return an <OK: status> for the <startup>.
}

(Handle File Created: File Event Handler) {
    Extract the <path> from the <event: path>.

    (* Read the new file *)
    Read the <content> from the <file: path>.

    (* Send to external API for processing *)
    Request the <result> to "https://api.processor.com/analyze" with <content>.

    (* Write processed result *)
    Create the <output-path> with "./outbox/processed.json".
    Write <result> to the <file: output-path>.

    Log "Processed: " to the <console>.
    Log <path> to the <console>.
    Return an <OK: status> for the <processing>.
}
```

### 7.3 Data Format Converter

```aro
(Application-Start: Data Converter) {
    (* Read CSV data *)
    Read the <records> from the <file: "./input/data.csv">.

    (* Write to multiple formats *)
    Write <records> to the <file: "./output/data.json">.
    Write <records> to the <file: "./output/data.yaml">.
    Write <records> to the <file: "./output/report.md">.
    Write <records> to the <file: "./output/backup.sql">.

    Log "Converted data to 4 formats" to the <console>.
    Return an <OK: status> for the <conversion>.
}
```

---

## 8. Grammar Extensions

### 8.1 Sink Action Syntax

```ebnf
sink_statement = action_verb , expression , "to" , [article] , object_noun , "." ;

expression = string_literal
           | variable_reference
           | object_literal
           | array_literal ;
```

### 8.2 Socket Operations

```ebnf
listen_statement = "<Listen>" , "on" , "port" , integer , "as" , identifier , "." ;
connect_statement = "<Connect>" , "to" , host_reference , "on" , "port" , integer , "as" , identifier , "." ;
send_statement = "<Send>" , expression , "to" , "the" , identifier , "." ;
broadcast_statement = "<Broadcast>" , expression , "to" , "the" , identifier , "." ;
close_statement = "<Close>" , "the" , identifier , "." ;

host_reference = "host:" , string_literal ;
```

### 8.3 File Operations

```ebnf
read_statement = "<Read>" , "the" , result , "from" , "the" , file_object , "." ;
write_statement = "<Write>" , expression , "to" , "the" , file_object , "." ;
list_statement = "<List>" , "the" , result , "from" , "the" , directory_object , [matching_clause] , [recursive_clause] , "." ;
stat_statement = "<Stat>" , "the" , result , "for" , "the" , file_or_directory , "." ;
exists_statement = "<Exists>" , "the" , result , "for" , "the" , file_or_directory , "." ;
make_statement = "<Make>" , "the" , type , "at" , "the" , path_object , "." ;
copy_statement = "<Copy>" , "the" , source , "to" , "the" , destination , "." ;
move_statement = "<Move>" , "the" , source , "to" , "the" , destination , "." ;
append_statement = "<Append>" , expression , "to" , "the" , file_object , "." ;

file_object = "<file:" , string_literal , ">" ;
directory_object = "<directory:" , string_literal , ">" ;
matching_clause = "matching" , string_literal ;
recursive_clause = "recursively" ;
```
