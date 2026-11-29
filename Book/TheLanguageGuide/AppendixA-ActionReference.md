# Appendix A: Action Reference

Complete reference for all built-in actions in ARO.

## Quick Reference Table

The **Role** column is the action's actual `ActionRole` in the runtime — one of
`REQUEST`, `OWN`, `RESPONSE`, `EXPORT`, or `SERVER`. (Terminal, File, Git, Test,
and State are functional *domains*, not roles — see the detailed sections.)

| Action | Role | Description | Example |
|--------|------|-------------|---------|
| **Extract** | REQUEST | Pull data from structured source | `Extract the <id> from the <request: params>.` |
| **Retrieve** | REQUEST | Fetch from repository | `Retrieve the <user> from the <users> where id is <id>.` |
| **Request** | REQUEST | Make HTTP request | `Request the <data> from the <api-url>.` |
| **Read** | REQUEST | Read from file or URL | `Read the <config> from the <file: "./config.json">.` |
| **Probe** | REQUEST | Check reachability of a target | `Probe the <reachability> from <target>.` |
| **Stream** | REQUEST | Stream a file line-by-line (O(1) memory) or subscribe to SSE/WebSocket | `Stream the <lines> from "./bigfile.dat".` |
| **List** | REQUEST | List directory contents | `List the <files> from the <directory: src-path>.` |
| **Stat** | REQUEST | Get file metadata | `Stat the <info> for the <file: "./doc.pdf">.` |
| **Exists** | REQUEST | Check file existence | `Exists the <found> for the <file: "./config.json">.` |
| **Receive** | REQUEST | Receive event data | `Receive the <message> from the <event>.` |
| **Prompt** | REQUEST | Prompt for text input | `Prompt the <name> with "Enter name: ".` |
| **Select** | REQUEST | Present a selection menu | `Select the <env> from the <options> with "Choose: ".` |
| **Pull** | REQUEST | Pull remote changes from `<git>` | `Pull the <updates> from the <git>.` |
| **Clone** | REQUEST | Clone a remote Git repository | `Clone the <repo> from the <git> with { url: "...", path: "./out" }.` |
| **Create** | OWN | Create new data | `Create the <user> with { name: "Alice" }.` |
| **Compute** | OWN | Perform calculations | `Compute the <total> for the <items>.` |
| **Transform** | OWN | Convert/map data | `Transform the <dto> from the <entity>.` |
| **Validate** | OWN | Check against rules | `Validate the <data> for the <schema>.` |
| **Compare** | OWN | Compare values | `Compare the <hash> against the <stored>.` |
| **Parse** | OWN | Parse structured text | `Parse the <document> from the <html-content>.` |
| **Execute** | OWN | Execute shell command | `Execute the <result> for the <command: "ls"> with "-la".` |
| **Update** | OWN | Modify existing data | `Update the <user> with <changes>.` |
| **Clear** | OWN | Clear the terminal screen | `Clear the <screen> for the <terminal>.` |
| **Accept** | OWN | Accept state transition | `Accept the <transition: draft_to_placed> on <order: status>.` |
| **Call** | OWN | Call external API / plugin | `Call the <result> via <API: POST /users>.` |
| **Sleep** | OWN | Pause execution | `Sleep the <pause> for 2.` |
| **Stage** | OWN | Stage files for Git commit | `Stage the <files> to the <git> with ".".` |
| **Checkout** | OWN | Switch Git branches | `Checkout the <branch> from the <git> with "feature/x".` |
| **Map** | OWN | Transform collection elements | `Map the <names> from the <users: name>.` |
| **Filter** | OWN | Select matching elements | `Filter the <active> from the <users> where <status> is "active".` |
| **Group** | OWN | Partition collection by field | `Group the <by-status> from the <orders> by "status".` |
| **Reduce** | OWN | Aggregate collection | `Reduce the <total> from the <items> with sum(<amount>).` |
| **Sort** | OWN | Order collection | `Sort the <users> by <name>.` |
| **Split** | OWN | Split string by regex | `Split the <parts> from the <string> by /,/.` |
| **Join** | OWN | Join collection to string | `Join the <csv> from <parts> with ",".` |
| **Merge** | OWN | Combine data | `Merge the <existing-user> with <update-data>.` |
| **Delete** | OWN | Remove data | `Delete the <user> from the <users> where id is <id>.` |
| **Return** | RESPONSE | Return result | `Return an <OK: status> with <data>.` |
| **Throw** | RESPONSE | Throw error | `Throw a <NotFound: error> for the <user>.` |
| **Log** | RESPONSE | Write to logs | `Log "Done" to the <console>.` |
| **Send** | RESPONSE | Send to destination | `Send the <email> to the <recipient>.` |
| **Write** | RESPONSE | Write to file or URL | `Write the <data> to the <file: "./out.txt">.` |
| **Append** | RESPONSE | Append to file | `Append the <line> to the <file: "./log.txt">.` |
| **Notify** | RESPONSE | Send notification | `Notify the <admin> with "alert".` |
| **Broadcast** | RESPONSE | Send to all connections | `Broadcast the <msg> to the <server>.` |
| **Render** | RESPONSE | Render a template to a sink | `Render the <screen> to the <console>.` |
| **Store** | RESPONSE | Save to repository | `Store the <user> into the <users>.` |
| **Publish** | EXPORT | Make globally available | `Publish as <config> <settings>.` |
| **Emit** | EXPORT | Emit domain event | `Emit a <UserCreated: event> with <user>.` |
| **Schedule** | EXPORT | Schedule a recurring event | `Schedule the <heartbeat> with 30.` |
| **Commit** | EXPORT | Create a Git commit | `Commit the <result> to the <git> with "feat: add x".` |
| **Push** | EXPORT | Push commits to Git remote | `Push the <result> to the <git>.` |
| **Tag** | EXPORT | Create a Git tag | `Tag the <release> for the <git> with "v1.0.0".` |
| **Make** | SERVER | Create directory | `Make the <dir> to the <path: "./out">.` |
| **Copy** | SERVER | Copy file/directory | `Copy the <file: "./a.txt"> to the <destination: "./b.txt">.` |
| **Move** | SERVER | Move/rename file | `Move the <file: "./old.txt"> to the <destination: "./new.txt">.` |
| **Start** | SERVER | Start a service | `Start the <http-server> with <contract>.` |
| **Stop** | SERVER | Stop a service | `Stop the <http-server> with <application>.` |
| **Listen** | SERVER | Attach a listener to a stream | `Listen the <keyboard> to the <stdin>.` |
| **Connect** | SERVER | Connect a socket client | `Connect the <conn> to the <host> with { port: 5432 }.` |
| **Close** | SERVER | Close connection | `Close the <connection>.` |
| **Keepalive** | SERVER | Keep app running | `Keepalive the <app> for the <events>.` |
| **Given** | OWN | Test precondition | `Given the <user> with { name: "Test" }.` |
| **When** | OWN | Test action | `When the <action> from the <input>.` |
| **Then** | OWN | Test expectation | `Then the <result> with <expected>.` |
| **Assert** | OWN | Assert condition | `Assert the <value> for the <expected>.` |

## Action Categories

The runtime classifies every action into one of **five** roles (`ActionRole`):

| Role | Meaning | Data Flow |
|----------|------|-----------|
| REQUEST | Bring data in | External -> Internal |
| OWN | Transform data internally | Internal -> Internal |
| RESPONSE | Send results out | Internal -> External |
| EXPORT | Publish/persist beyond scope | Internal -> External |
| SERVER | Service & lifecycle management | System operations |

Actions are additionally grouped by *domain* (Terminal, File, Git, Test, State)
in the sections below — those are organizational groupings for discoverability,
not separate roles.

---

## REQUEST Actions

### Extract

Pulls data from a structured source.

**Syntax:**
```aro
Extract the <result> from the <source: property>.
Extract the <result: specifier> from the <list>.
```

**Examples:**
```aro
Extract the <user-id> from the <request: parameters>.
Extract the <body> from the <request: body>.
Extract the <token> from the <request: headers.Authorization>.
Extract the <email> from the <user: email>.
Extract the <order> from the <event: order>.
```

**List Element Access (ARO-0038):**

Extract specific elements from arrays using result specifiers:

```aro
(* Keywords *)
Extract the <item: first> from the <list>.
Extract the <item: last> from the <list>.

(* Numeric index: 0 = last, 1 = second-to-last *)
Extract the <item: 0> from the <list>.
Extract the <item: 1> from the <list>.

(* Range: elements 2, 3, 4, 5 *)
Extract the <subset: 2-5> from the <list>.

(* Pick: elements at indices 0, 3, 7 *)
Extract the <selection: 0,3,7> from the <list>.
```

| Specifier | Returns |
|-----------|---------|
| `first` | First element |
| `last` | Last element |
| `0` | Last element (reverse indexing) |
| `n` | Element at (count - 1 - n) |
| `2-5` | Array of elements |
| `0,3,7` | Array of elements |

**Valid Prepositions:** `from`

---

### Retrieve

Fetches data from a repository or from the `<git>` system object.

**Syntax:**
```aro
Retrieve the <result> from the <repository> [where <condition>].
Retrieve the <status|log|branch> from the <git>.
```

**Examples:**
```aro
Retrieve the <user> from the <user-repository>.
Retrieve the <user> from the <user-repository> where <id> is <user-id>.
Retrieve the <orders> from the <order-repository> where <status> is "pending".
Retrieve the <products> from the <repository> where <category> is <cat> and <active> is true.

(* Git: status, log, branch *)
Retrieve the <status> from the <git>.
Retrieve the <log>    from the <git>.
Retrieve the <branch> from the <git>.
```

See Chapter 48 for the full Git action surface.

**Valid Prepositions:** `from`

---

### Request

Makes HTTP requests to external URLs or APIs.

**Syntax:**
```aro
Request the <result> from <url>.              (* GET request *)
Request the <result> to <url> with <data>.    (* POST request *)
Request the <result> via PUT the <url> with <data>.  (* Explicit method *)
```

**Examples:**
```aro
(* GET request *)
Create the <api-url> with "https://api.open-meteo.com/v1/forecast".
Request the <weather> from the <api-url>.

(* POST request *)
Create the <user-data> with { name: "Alice", email: "alice@example.com" }.
Request the <result> to the <api-url> with <user-data>.

(* PUT/DELETE/PATCH via explicit method *)
Request the <result> via PUT the <url> with <update-data>.
Request the <result> via DELETE the <url>.
```

**Response Metadata:**
After a request, these variables are available:
- `result` - Parsed response body (JSON as map/list, or string)
- `result.statusCode` - HTTP status code (e.g., 200, 404)
- `result.headers` - Response headers as map
- `result.isSuccess` - Boolean: true if status 200-299

**Valid Prepositions:** `from`, `to`, `via`

---

### Read

Reads from files or URLs. When reading from URLs, performs an HTTP GET request.

**Syntax:**
```aro
(* Read from file *)
Read the <result> from the <file: path>.
Read the <result: type> from the <file: path>.

(* Read from URL - HTTP GET (ARO-0052) *)
Read the <result> from the <url: "https://...">.
Read the <result> from the <url: "https://..."> with { headers: {...}, timeout: 30 }.
```

**Examples:**
```aro
(* File I/O *)
Read the <content> from the <file: "./data.txt">.
Read the <config: JSON> from the <file: "./config.json">.
Read the <image: bytes> from the <file: "./logo.png">.

(* URL I/O - HTTP GET *)
Read the <users> from the <url: "https://api.example.com/users">.
Read the <data> from the <url: "https://api.example.com/protected"> with {
    headers: { Authorization: "Bearer ${token}" }
}.
```

**URL Format Detection:**
Response is automatically parsed based on `Content-Type` header (JSON, XML, CSV, YAML, etc.).

**Valid Prepositions:** `from`

---

### Stream

Reads a local file line by line as a lazy stream, or subscribes to an SSE / WebSocket source.

**Syntax:**
```aro
(* File streaming — yields one line at a time, O(1) memory *)
Stream the <result> from <file-path>.

(* SSE streaming — emits a domain event for each server-sent message *)
Stream the <event-name> from <https-url>.
Stream the <event-name> from <https-url> with { headers: {...}, retry: 3.0, timeout: 30.0 }.

(* WebSocket streaming *)
Stream the <event-name> from <wss-url>.
```

**Examples:**
```aro
(* Stream a large log file — O(1) memory regardless of file size *)
Stream the <log-lines> from "./access.log".
for each <line> in <log-lines> {
    (* process one line at a time *)
}

(* Stream and accumulate *)
Stream the <data-lines> from "./numbers.dat".
for each <raw-line> in <data-lines> {
    Transform the <value: float> from the <raw-line>.
    (* ... accumulate into repository ... *)
}

(* SSE streaming — stays alive and fires handlers for each message *)
Stream the <price-update> from "https://api.example.com/prices/stream".
Keepalive the <application> for the <events>.
```

**File vs Network source:**

| Source prefix | Behaviour |
|---|---|
| `/`, `./`, `../`, plain path | Lazy line-by-line file read (O(1) memory) |
| `http://` or `https://` | SSE connection with automatic reconnection |
| `ws://` or `wss://` | WebSocket connection with automatic reconnection |

**Notes:**
- File mode does not perform format detection. Lines are yielded as raw `String` values.
- `Compute the <n: count> from <stream>.` throws a runtime error (counting materialises the stream). Use `Read` + `Split` if you need the count before iterating.
- `Task.yield()` is called every 500 iterations, keeping all CPU cores available during large loops.
- SSE and WebSocket mode emits a `DomainEvent` per message and requires `Keepalive` to process events.

**Valid Prepositions:** `from`, `with`

---

### Execute

Executes shell commands on the host system and returns structured results.

**Syntax:**
```aro
(* Preferred: command in object specifier *)
Execute the <result> for the <command: "uptime">.
Execute the <result> for the <command: "ls"> with "-la".
Execute the <result> for the <command: "ls"> with ["-l", "-a", "-h"].

(* Legacy: full command in with clause *)
Execute the <result> for the <command> with "ls -la".
Execute the <result> for the <command> with <variable>.

(* Configuration object *)
Execute the <result> on the <system> with {
    command: "command-string",
    workingDirectory: "/path",
    timeout: 30000
}.

(* Argument vector with options: no shell, same option names *)
Execute the <result> for the <command: "tool"> with {
    args: ["--name", "two words"],
    timeout: 0,
    stdout: "terminal",
    stderr: "terminal"
}.
```

**Result Object:**
The Execute action returns a structured result with the following fields:
- `result.error` - Boolean: true if command failed (non-zero exit code)
- `result.message` - Human-readable status message
- `result.output` - Command stdout, then stderr (stderr alone if the command failed)
- `result.stdout` - Standard output only
- `result.stderr` - Standard error only
- `result.exitCode` - Process exit code (0 = success, -1 = timeout)
- `result.command` - The executed command string

**Examples:**
```aro
(* Preferred syntax *)
Execute the <listing> for the <command: "ls"> with "-la".
Return an <OK: status> for the <listing>.

(* With error handling *)
Execute the <result> for the <command: "df"> with "-h".
Log <result: message> to the <console> when <result: error> = true.
Return an <Error: status> for the <result> when <result: error> = true.
Return an <OK: status> for the <result>.

(* Using array for multiple arguments *)
Execute the <processes> for the <command: "ps"> with ["aux"].

(* With configuration options *)
Execute the <result> on the <system> with {
    command: "npm install",
    workingDirectory: "/app",
    timeout: 60000
}.
```

**Configuration Options:**
When using object syntax, these options are available:
- `command` (required) - The shell command to execute
- `workingDirectory` - Working directory (default: current)
- `timeout` - Timeout in milliseconds (default: 30000)
- `shell` - Shell to use (default: /bin/sh)
- `environment` - Additional environment variables as object

**Security Note:**
Be cautious when constructing commands from user input. Always validate and sanitize input to prevent command injection.

**Valid Prepositions:** `for`, `on`, `with`

---

## OWN Actions

### Create

Creates new data structures.

**Syntax:**
```aro
Create the <result> with <data>.
```

**Examples:**
```aro
Create the <user> with <user-data>.
Create the <response> with { message: "Success" }.
Create the <order> with {
    items: <items>,
    total: <total>,
    customer: <customer-id>
}.
```

**Valid Prepositions:** `with`

---

### Compute

Performs calculations and transformations.

**Syntax:**
```aro
Compute the <result> for the <input>.
Compute the <result> from <expression>.
Compute the <result: operation> from <input>.
Compute the <result: operation> from <input> with <second-input>.
```

**Built-in Operations:**

| Operation | Description | Example |
|-----------|-------------|---------|
| `length`, `count` | Count elements | `Compute the <len: length> from <text>.` |
| `uppercase` | Convert to UPPERCASE | `Compute the <upper: uppercase> from <text>.` |
| `lowercase` | Convert to lowercase | `Compute the <lower: lowercase> from <text>.` |
| `hash` | Compute hash value | `Compute the <h: hash> from <password>.` |
| `intersect` | Find common elements | `Compute the <common: intersect> from <a> with <b>.` |
| `difference` | Find elements in A not in B | `Compute the <diff: difference> from <a> with <b>.` |
| `union` | Combine all unique elements | `Compute the <all: union> from <a> with <b>.` |

**Examples:**
```aro
(* Basic computations *)
Compute the <total> for the <items>.
Compute the <hash> for the <password>.
Compute the <sum> from <a> + <b>.

(* Set operations *)
Create the <list-a> with [2, 3, 5].
Create the <list-b> with [1, 2, 3, 4].
Compute the <common: intersect> from <list-a> with <list-b>.
(* Result: [2, 3] *)

Compute the <a-only: difference> from <list-a> with <list-b>.
(* Result: [5] *)
```

**Valid Prepositions:** `for`, `from`, `with`

---

### Transform

Converts or maps data.

**Syntax:**
```aro
Transform the <result> from the <source>.
Transform the <result> from the <source> with <modifications>.
```

**Examples:**
```aro
Transform the <dto> from the <entity>.
Transform the <updated-user> from the <user> with <updates>.
Transform the <response> from the <data>.
```

**Valid Prepositions:** `from`

---

### Validate

Checks data against rules.

**Syntax:**
```aro
Validate the <data> for the <schema>.
```

**Examples:**
```aro
Validate the <user-data> for the <user-schema>.
Validate the <email> for the <email-pattern>.
Validate the <order> for the <order-rules>.
```

**Valid Prepositions:** `for`

---

### Compare

Compares two values.

**Syntax:**
```aro
Compare the <value1> against the <value2>.
```

**Examples:**
```aro
Compare the <password-hash> against the <stored-hash>.
Compare the <signature> against the <expected>.
```

**Valid Prepositions:** `against`

---

### Split

Splits a string into an array of parts using a regex delimiter.

**Syntax:**
```aro
Split the <parts> from the <string> by /delimiter/.
```

**Examples:**
```aro
(* Split CSV line by comma *)
Create the <csv-line> with "apple,banana,cherry".
Split the <fruits> from the <csv-line> by /,/.
(* fruits = ["apple", "banana", "cherry"] *)

(* Split by whitespace *)
Split the <words> from the <sentence> by /\s+/.

(* Split by multiple delimiters *)
Split the <tokens> from the <code> by /[;,\s]+/.

(* Case-insensitive split *)
Split the <sections> from the <text> by /SECTION/i.
```

**Behavior:**
- Returns an array of strings between delimiter matches
- If no match is found, returns original string as single-element array
- Empty strings included when delimiters are adjacent
- Supports regex flags: `i` (case-insensitive), `s` (dotall), `m` (multiline)

**Valid Prepositions:** `from` (with `by` clause)

---

### Join

Concatenates a collection of values into a single string using a separator. The complement of `Split`.

**Syntax:**
```aro
Join the <result> from <collection> with "separator".
```

**Examples:**
```aro
(* Join with comma *)
Create the <parts> with ["apple", "banana", "cherry"].
Join the <csv> from <parts> with ",".
(* csv = "apple,banana,cherry" *)

(* Join with space *)
Join the <sentence> from <words> with " ".

(* Join without separator *)
Join the <compact> from <parts> with "".

(* Round-trip with Split *)
Split the <tokens> from <text> by /,/.
Join the <restored> from <tokens> with ",".
```

**Behavior:**
- Converts each element to a string before joining
- Empty separator produces concatenation with no delimiter
- Single-element collection returns that element as a string

**Valid Prepositions:** `from` (with `with` clause)

---

### Merge

Combines two data structures together. The source values are merged into the target, with source values overwriting target values for matching keys.

**Syntax:**
```aro
Merge the <target> with <source>.
Merge the <target> from <source>.
```

**Examples:**
```aro
(* Merge update data into existing entity *)
Retrieve the <existing-user> from the <user-repository> where id is <id>.
Extract the <update-data> from the <request: body>.
Merge the <existing-user> with <update-data>.
Store the <existing-user> into the <user-repository>.

(* Combine configuration objects *)
Merge the <defaults> with <overrides>.

(* Concatenate arrays *)
Merge the <all-items> with <new-items>.

(* Concatenate strings *)
Merge the <greeting> with <name>.
```

**Supported Types:**
- **Dictionaries**: Source keys overwrite target keys; other target keys preserved
- **Arrays**: Source elements appended to target array
- **Strings**: Source string concatenated to target string

**Valid Prepositions:** `with`, `into`, `from`

---

### Group

Partitions a collection into sub-collections based on a field value. Returns a dictionary mapping each unique field value to an array of matching items.

**Syntax:**
```aro
Group the <result> from the <collection> by "fieldName".
```

**Examples:**
```aro
(* Group orders by status *)
Create the <orders> with [
    { id: 1, status: "active", amount: 100 },
    { id: 2, status: "pending", amount: 250 },
    { id: 3, status: "active", amount: 500 }
].
Group the <status-groups> from the <orders> by "status".
(* Result: { "active": [{id:1,...}, {id:3,...}], "pending": [{id:2,...}] } *)

(* Group users by role *)
Group the <role-groups> from the <users> by "role".

(* Extract a specific group and aggregate *)
Extract the <active-orders> from the <status-groups: active>.
Reduce the <active-total: Float> from the <active-orders>
    with sum(<amount>).
```

**Behavior:**
- Returns a dictionary where keys are unique field values and values are arrays of matching items
- Items missing the specified field are excluded from the result
- The original collection is not modified (immutability)

**Valid Prepositions:** `from` (with `by` clause)

---

### Update

Modifies fields of an existing in-memory object. Supports two forms:

- **Single-field**: targets one field via the colon qualifier on the result
- **Multi-field**: provides an object literal whose keys are merged into the target

**Syntax:**
```aro
(* Single-field *)
Update the <obj: field> with <value>.
Update the <obj: field> with <value> when <condition>.

(* Multi-field — merges all provided keys into the object *)
Update the <obj> with { field1: <value1>, field2: <value2> }.
Update the <obj> with { field1: <value1>, field2: <value2> } when <condition>.
```

**Examples:**
```aro
(* Single-field update *)
Update the <user: role> with "admin".
Update the <order: status> with "shipped" when <payment-confirmed>.

(* Multi-field update — four lines become one *)
Update the <tracker> with {
    modified: <stat-entry: modified>,
    fileId:   <stat-entry: id>,
    filePath: <stat-entry: path>,
    fileSize: <stat-entry: size>
} when <newer-entry>.

(* Update from another object's fields *)
Create the <patch> with { role: "editor", department: "engineering" }.
Update the <profile> with {
    role:       <patch: role>,
    department: <patch: department>
}.
```

**Behaviour:**
- Only the keys listed in the object literal are updated; all other fields are preserved
- The `when` guard is evaluated before any field is written; if false the object is unchanged
- Field access expressions (`<obj: field>`) are valid on the right-hand side

**Valid Prepositions:** `with`, `to`, `for`, `from`

---

## RESPONSE Actions

### Return

Returns a result with status.

**Syntax:**
```aro
Return [article] <status> [with <data>] [for <context>].
```

**Examples:**
```aro
Return an <OK: status> with <data>.
Return a <Created: status> with <resource>.
Return a <NoContent: status> for the <deletion>.
Return a <BadRequest: status> with <errors>.
Return a <NotFound: status> for the <missing: user>.
```

**Valid Prepositions:** `with`, `for`

---

### Throw

Throws an error.

**Syntax:**
```aro
Throw [article] <error-type> for the <context>.
```

**Examples:**
```aro
Throw a <ValidationError> for the <invalid: input>.
Throw a <NotFoundError> for the <missing: user>.
Throw an <AuthenticationError> for the <invalid: token>.
```

**Valid Prepositions:** `for`

---

## EXPORT Actions

### Store

Saves to a repository. Triggers repository observers for new entries and updates.

**Syntax:**
```aro
Store the <data> into the <repository>.
```

**Examples:**
```aro
Store the <user> into the <user-repository>.
Store the <order> into the <order-repository>.
```

**Behavior:**
- Triggers `created` event for new entries (observers fire)
- Triggers `updated` event when existing item (by ID) is modified
- Duplicates (same value) are ignored — no event fires
- Binds `new-entry` variable: `1` for new, `0` for duplicate

**Valid Prepositions:** `into`

See Chapter 36 (Repositories) for observer patterns.

---

### Publish

Makes variables globally available.

**Syntax:**
```aro
Publish as <alias> <variable> [when <condition>].
```

**Examples:**
```aro
Publish as <app-config> <config>.
Publish as <current-user> <user>.
Publish as <headline-score> <score> when <score> > 50.
```

Publishing is an effect, and it takes the same `when` guard every action
statement takes. A false guard leaves the alias unpublished.

**Valid Prepositions:** `as`

---

### Log

**Role:** RESPONSE
**Verbs:** log, print, output, debug
**Prepositions:** to, for, with

Outputs messages to console (stdout or stderr).

**Syntax:**
```aro
Log <message> to the <console>.
Log <message> to the <console: output>.
Log <message> to the <console: error>.
Log "literal message" to the <console>.
```

**Qualifiers:**
- `(none)` or `output` → stdout (standard output)
- `error` → stderr (standard error)

**Examples:**
```aro
(* Standard output *)
Log "Server started successfully" to the <console>.

(* Error output *)
Log "Warning: Configuration file not found" to the <console: error>.
Log <error-message> to the <console: error>.

(* Data pipeline - stdout for data, stderr for diagnostics *)
Log <json-data> to the <console>.
Log "Processed 1000 records" to the <console: error>.
```

**Output Contexts:**
- **machine:** JSON format
- **human:** Clean readable output
- **developer:** Diagnostic format with feature set name

**Use Cases:**
- Separate data output from diagnostic messages
- Error logging in production
- Pipeline scripts where stdout is piped

---

### Send

Sends data to external destinations using sink syntax (ARO-0043).

**Syntax:**
```aro
Send <value> to the <destination>.
```

**Examples:**
```aro
Send "Hello" to the <connection>.
Send <data> to the <connection>.
Send <email> to the <user: email>.
Send <notification> to the <push-service>.
```

**Valid Prepositions:** `to`

---

### Emit

Emits domain events.

**Syntax:**
```aro
Emit [article] <event-type: event> with <data>.
```

**Examples:**
```aro
Emit a <UserCreated: event> with <user>.
Emit an <OrderPlaced: event> with <order>.
Emit a <PaymentProcessed: event> with <payment>.
```

**Valid Prepositions:** `with`

---

### Notify

Sends notifications to a user, an object, or every item in a collection. The action automatically emits a `NotificationSentEvent` for each notified target, and these events can be handled by feature sets with `NotificationSent Handler` business activity.

**Verbs:** `notify`, `alert`, `signal`

**Syntax:**

Two forms are supported depending on how you structure the arguments:

```aro
(* Form 1: target is the result, message is the "with" payload *)
Notify the <target> with <message>.

(* Form 2: message is the result, recipient is the "to" object *)
Notify the <message> to the <recipient>.
```

Form 1 (`with`) treats the result variable as the entity being notified. This is the preferred form when you want handlers to access the notified object's fields (for example, to use a `when` guard). Form 2 (`to`) is equivalent but places the notification message in the result position.

**Collection Dispatch:**
When the target (or recipient) resolves to a list, the runtime emits one `NotificationSentEvent` per item. Each event carries the item as the target value, allowing handlers to inspect the item's fields independently.

**Examples:**
```aro
(* Notify a single user object *)
Create the <alice> with { name: "Alice", age: 30, email: "alice@example.com" }.
Notify the <alice> with "Welcome to ARO!".

(* Notify every item in a collection — one event per item *)
Create the <group> with [
    { name: "Bob",   age: 14 },
    { name: "Carol", age: 25 },
    { name: "Eve",   age: 20 }
].
Notify the <group> with "Hello everyone!".

(* Legacy to-form *)
Notify the <welcome-message> to the <user>.
Alert the <system-warning> to the <admin>.
Signal the <shutdown-notice> to the <processes>.
```

**NotificationSent Handler:**
Feature sets subscribe to notification events by using `NotificationSent Handler` as their business activity. A `when` guard on the handler declaration acts as a per-delivery filter — the guard is evaluated before the handler body runs, and the target object's fields are available directly in the condition:

```aro
(* Unconditional handler — fires for every notification *)
(Log All Notifications: NotificationSent Handler) {
    Extract the <message> from the <event: message>.
    Log "Notification: " ++ <message> to the <console>.
    Return an <OK: status> for the <logging>.
}

(* Conditional handler — fires only when age >= 16 *)
(Greet User: NotificationSent Handler) when <age> >= 16 {
    Extract the <user> from the <event: user>.
    Extract the <name> from the <user: name>.
    Log "hello " ++ <name> to the <console>.
    Return an <OK: status> for the <notification>.
}
```

In the second handler, `<age>` is resolved from the notified object's fields before the body executes. If the condition is false, the handler is silently skipped for that delivery.

**Event Payload:**
- `message` - The notification content
- `user` - The notified target object (when using the `with` form)
- `recipient` - Target name (when using the `to` form)
- `type` - One of: "notify", "alert", or "signal"

**Valid Prepositions:** `to`, `for`, `with`

> **See Also:** Section 5.4 (Handler Guards), Chapter 15.4 (Handler Guards) for a full explanation of the `when` guard on handler declarations.

---

### Write

Writes to files or URLs. When writing to URLs, performs an HTTP POST request.

**Syntax:**
```aro
(* Write to file *)
Write the <data> to the <file: path>.

(* Write to URL - HTTP POST (ARO-0052) *)
Write the <data> to the <url: "https://...">.
Write the <data> to the <url: "https://..."> with { headers: {...}, timeout: 30 }.
```

**Examples:**
```aro
(* File I/O *)
Write the <content> to the <file: "./output.txt">.
Write the <data: JSON> to the <file: "./data.json">.

(* URL I/O - HTTP POST *)
Write the <user> to the <url: "https://api.example.com/users">.
Write the <payload> to the <url: "https://api.example.com/submit"> with {
    headers: { Authorization: "Bearer ${token}" }
}.
```

**URL Serialization:**
Data is automatically serialized to JSON for dictionaries/arrays, or sent as plain text for strings.

**Valid Prepositions:** `to`

---

### Append

Appends content to a file.

**Syntax:**
```aro
Append the <data> to the <file: path>.
```

**Examples:**
```aro
Append the <log-line> to the <file: "./logs/app.log">.
Append the <entry> to the <file: "./data.txt">.
```

**Valid Prepositions:** `to`, `into`

---

### List

Lists directory contents.

**Syntax:**
```aro
Create the <dir-path> with "./path".
List the <result> from the <directory: dir-path>.
List the <result> from the <directory: dir-path> matching "pattern".
List the <result> from the <directory: dir-path> recursively.
```

**Examples:**
```aro
Create the <uploads-path> with "./uploads".
List the <entries> from the <directory: uploads-path>.
List the <aro-files> from the <directory: src-path> matching "*.aro".
List the <all-files> from the <directory: project-path> recursively.
```

**Valid Prepositions:** `from`

---

### Stat

Gets file or directory metadata.

**Syntax:**
```aro
Stat the <result> for the <file: path>.
Stat the <result> for the <directory: path>.
```

**Examples:**
```aro
Stat the <info> for the <file: "./document.pdf">.
Stat the <dir-info> for the <directory: "./src">.
```

**Result Properties:**
- `name` - file or directory name
- `path` - full path
- `size` - size in bytes
- `isFile` - true if file
- `isDirectory` - true if directory
- `created` - creation date (ISO 8601)
- `modified` - modification date (ISO 8601)
- `permissions` - Unix-style permissions

**Valid Prepositions:** `for`

---

### Exists

Checks if a file or directory exists.

**Syntax:**
```aro
Exists the <result> for the <file: path>.
Exists the <result> for the <directory: path>.
```

**Examples:**
```aro
Exists the <found> for the <file: "./config.json">.
Exists the <dir-exists> for the <directory: "./output">.
```

**Valid Prepositions:** `for`

---

### Make

Creates a directory with all intermediate directories.

**Syntax:**
```aro
Make the <result> to the <path: path>.
```

**Examples:**
```aro
Make the <output-dir> to the <path: "./output/reports/2024">.
```

**Valid Prepositions:** `to`, `for`

---

### Copy

Copies files or directories.

**Syntax:**
```aro
Copy the <file: source> to the <destination: dest>.
Copy the <directory: source> to the <destination: dest>.
```

**Examples:**
```aro
Copy the <file: "./template.txt"> to the <destination: "./copy.txt">.
Copy the <directory: "./src"> to the <destination: "./backup/src">.
```

**Valid Prepositions:** `to`

---

### Move

Moves or renames files and directories.

**Syntax:**
```aro
Move the <file: source> to the <destination: dest>.
Move the <directory: source> to the <destination: dest>.
```

**Examples:**
```aro
Move the <file: "./draft.txt"> to the <destination: "./final.txt">.
Move the <directory: "./temp"> to the <destination: "./processed">.
```

**Valid Prepositions:** `to`

---

### Delete

Removes data.

**Syntax:**
```aro
Delete the <target> from the <source> [where <condition>].
Delete the <file: path>.
```

**Examples:**
```aro
Delete the <user> from the <user-repository> where <id> is <user-id>.
Delete the <removed> from the <file: "./temp.txt">.
Delete the <sessions> from the <repository> where <expired> is true.
```

**Valid Prepositions:** `from`

---

## TERMINAL Actions

### Prompt

Prompts the user for text input via the terminal. Use the `hidden` qualifier to mask sensitive input such as passwords.

**Syntax:**
```aro
Prompt the <result> with "message".
Prompt the <result: hidden> with "message".
```

**Examples:**
```aro
Prompt the <username> with "Enter username: ".
Prompt the <password: hidden> with "Password: ".
```

**Valid Prepositions:** `with`, `from` | **Aliases:** `ask`

---

### Select

Presents a numbered selection menu to the user and captures their choice.

**Syntax:**
```aro
Select the <result> from the <options> with "prompt message".
```

**Examples:**
```aro
Select the <environment> from the <environments> with "Select environment: ".
Select the <action> from the <available-actions> with "What do you want to do? ".
```

**Valid Prepositions:** `from`, `with` | **Aliases:** `choose`

---

### Clear

Clears the terminal screen.

**Syntax:**
```aro
Clear the <screen> for the <terminal>.
```

**Examples:**
```aro
Clear the <screen> for the <terminal>.
```

**Valid Prepositions:** `for`

---

## SERVICE Actions

### Start

Starts a service. All services use the standardized `with` preposition.

**Syntax:**
```aro
(* HTTP server from OpenAPI contract *)
Start the <http-server> with <contract>.

(* Socket server with port configuration *)
Start the <socket-server> with { port: 9000 }.

(* File monitor with directory path *)
Start the <file-monitor> with ".".
Start the <file-monitor> with { directory: "./data" }.
```

**Examples:**
```aro
Start the <http-server> with <contract>.
Start the <socket-server> with { port: 9000 }.
Start the <file-monitor> with "./uploads".
```

**Valid Prepositions:** `with`

---

### Stop

Stops a service gracefully.

**Syntax:**
```aro
Stop the <service> with <application>.
```

**Examples:**
```aro
Stop the <http-server> with <application>.
Stop the <socket-server> with <application>.
Stop the <file-monitor> with <application>.
```

**Valid Prepositions:** `with`

---

### Listen

Attaches a listener to a stream or event channel (for example keyboard input on
stdin). There is no `on port` form — TCP servers are started with
`Start the <socket-server> with { port: N }`.

**Syntax:**
```aro
Listen the <result> to the <stream>.
Listen the <result> on the <channel>.
```

**Examples:**
```aro
Listen the <keyboard> to the <stdin>.
Listen the <incoming> on the <event-channel>.
```

**Valid Prepositions:** `on`, `for`, `to`

---

### Connect

Connects a socket client to a host. The port is supplied in the `with` object.

**Syntax:**
```aro
Connect the <result> to the <host> with { port: <number> }.
```

**Examples:**
```aro
Create the <host> with "localhost".
Connect the <conn> to the <host> with { port: 5432 }.
```

**Valid Prepositions:** `to`, `with`

---

### Close

Closes connections.

**Syntax:**
```aro
Close the <result> with <target>.
```

`Close` takes `from` or `with` — the object names what is being closed,
and the result names the outcome.

**Examples:**
```aro
Close the <session> with <connection>.
Close the <server> with <application>.
Close the <pool> from the <database-connections>.
```

**Valid Prepositions:** None

---

### Call

Makes API calls.

**Syntax:**
```aro
Call the <result> via <api-reference> [with <data>].
```

**Examples:**
```aro
Call the <result> via <UserAPI: POST /users> with <user-data>.
Call the <response> via <PaymentAPI: POST /charge> with <payment>.
```

**Valid Prepositions:** `via`, `with`

---

### Broadcast

Sends to all connections.

**Syntax:**
```aro
Broadcast the <message> to the <server>.
```

**Examples:**
```aro
Broadcast the <message> to the <socket-server>.
Broadcast the <notification> to the <chat-server> with "User joined".
```

**Valid Prepositions:** `to`, `with`

---

### Keepalive

Keeps a long-running application alive to process events.

**Syntax:**
```aro
Keepalive the <application> for the <events>.
```

**Description:**
The `Keepalive` action blocks execution until a shutdown signal is received (SIGINT/SIGTERM). This is essential for applications that need to stay alive and process events, such as HTTP servers, file watchers, and socket servers.

**Examples:**
```aro
(* HTTP server auto-starts when openapi.yaml is present *)
(Application-Start: My API) {
    Log "API starting..." to the <console>.
    Keepalive the <application> for the <events>.
    Return an <OK: status> for the <startup>.
}

(Application-Start: File Watcher) {
    Watch the <directory> for the <changes> with "./watched".
    Keepalive the <application> for the <events>.
    Return an <OK: status> for the <startup>.
}
```

**Valid Prepositions:** `for`

---

## GIT Actions

Git actions operate on the `<git>` system object. With no qualifier, `<git>` refers to the current working directory; with a string qualifier (`<git: "/path">`) it points to an explicit repository. See Chapter 48 and [ARO-0080](../../Proposals/ARO-0080-git-actions.md).

### Stage

Stages files for the next Git commit.

**Syntax:**
```aro
Stage the <files> to the <git> with <pathspec>.
```

**Examples:**
```aro
Stage the <files> to the <git> with ".".
Stage the <files> to the <git> with "src/main.aro".
Stage the <files> to the <git> with ["a.txt", "b.txt"].
```

**Valid Prepositions:** `to`, `for`

---

### Commit

Creates a Git commit. Returns a commit object (`hash`, `short`, `message`, `author`) and emits `git.commit`.

**Syntax:**
```aro
Commit the <result> to the <git> with <message>.
```

**Examples:**
```aro
Commit the <commit> to the <git> with "feat: add login flow".
```

**Valid Prepositions:** `to`, `with`

---

### Push

Pushes local commits to the remote. Shells out to `git`. Emits `git.push`.

**Syntax:**
```aro
Push the <result> to the <git> [with <ref>].
```

**Examples:**
```aro
Push the <result> to the <git>.
```

**Valid Prepositions:** `to`, `with`

---

### Pull

Fetches and merges from the remote. Shells out to `git`. Emits `git.pull`.

**Syntax:**
```aro
Pull the <result> from the <git>.
```

**Examples:**
```aro
Pull the <updates> from the <git>.
```

**Valid Prepositions:** `from`

---

### Clone

Clones a remote repository. Shells out to `git`. Emits `git.clone`.

**Syntax:**
```aro
Clone the <result> from the <git> with { url: <url>, path: <path> [, branch: <ref>] }.
```

**Examples:**
```aro
Clone the <repo> from the <git> with {
    url: "https://github.com/user/repo.git",
    path: "./cloned"
}.

Clone the <repo> from the <git> with {
    url: "https://github.com/user/repo.git",
    path: "./cloned",
    branch: "main"
}.
```

**Valid Prepositions:** `from`, `with`

---

### Checkout

Switches branches. Emits `git.checkout`.

**Syntax:**
```aro
Checkout the <result> from the <git> with <ref>.
```

**Examples:**
```aro
Checkout the <branch> from the <git> with "feature/new".
Checkout the <branch> from the <git> with "main".
```

**Valid Prepositions:** `from`, `to`, `with`

---

### Tag

Creates a Git tag at the current commit. Emits `git.tag`.

**Syntax:**
```aro
Tag the <result> for the <git> with <name-or-object>.
```

**Examples:**
```aro
Tag the <release> for the <git> with "v1.0.0".

Tag the <release> for the <git> with {
    name: "v1.0.0",
    message: "First stable release"
}.
```

**Valid Prepositions:** `for`, `with`

---

## Action Summary Table

`Role` is the runtime `ActionRole`; `Domain` is the functional grouping used by
the sections above. Prepositions are the action's `validPrepositions`.

| Action | Role | Domain | Prepositions |
|--------|------|--------|--------------|
| Extract | REQUEST | Core | from |
| Retrieve | REQUEST | Repository | from |
| Request | REQUEST | HTTP | from, to, via, with |
| Read | REQUEST | File | from |
| Probe | REQUEST | Network | from, with |
| Receive | REQUEST | Socket | from, via |
| Stream / Subscribe | REQUEST | Streaming | from, with |
| List | REQUEST | File | from |
| Stat | REQUEST | File | for |
| Exists | REQUEST | File | for |
| Prompt | REQUEST | Terminal | with, from |
| Select | REQUEST | Terminal | from, with |
| Pull | REQUEST | Git | from |
| Clone | REQUEST | Git | from, with |
| Create | OWN | Core | with |
| Compute | OWN | Core | for, from, with |
| Transform | OWN | Core | from |
| Validate | OWN | Core | for |
| Compare | OWN | Core | against, with, to |
| Parse | OWN | Core | from |
| Execute | OWN | System | for, on, with |
| Update | OWN | Core | with |
| Map | OWN | Pipeline | from |
| Filter | OWN | Pipeline | from (where clause) |
| Group | OWN | Pipeline | from (by clause) |
| Reduce | OWN | Pipeline | from, with |
| Sort | OWN | Pipeline | for, with |
| Split | OWN | String | from (by clause) |
| Join | OWN | String | from |
| Merge | OWN | Core | with, from |
| Sleep | OWN | System | for, with |
| Accept | OWN | State | on |
| Call | OWN | Interop | via, with |
| Clear | OWN | Terminal | for |
| Delete | OWN | Repository | from, for |
| Stage | OWN | Git | to, for |
| Checkout | OWN | Git | from, to, with |
| Return | RESPONSE | Core | with, for |
| Throw | RESPONSE | Core | for |
| Log | RESPONSE | Output | to, for, with |
| Send | RESPONSE | Output | to, via, with |
| Write | RESPONSE | File | to |
| Append | RESPONSE | File | to, into |
| Notify | RESPONSE | Output | to, for, with |
| Broadcast | RESPONSE | Socket | to, via |
| Render | RESPONSE | Terminal | to |
| Store | RESPONSE | Repository | into, to |
| Publish | EXPORT | Core | as |
| Emit | EXPORT | Events | with |
| Schedule | EXPORT | Events | with |
| Commit | EXPORT | Git | to, with |
| Push | EXPORT | Git | to, with |
| Tag | EXPORT | Git | for, with |
| Make | SERVER | File | to, for, at |
| Copy | SERVER | File | to |
| Move | SERVER | File | to |
| Start | SERVER | Service | with |
| Stop | SERVER | Service | with |
| Listen | SERVER | Service | on, for, to |
| Connect | SERVER | Service | to, with |
| Close | SERVER | Service | - |
| Keepalive | SERVER | Service | for |
| Given | OWN | Test | with |
| When | OWN | Test | from |
| Then | OWN | Test | with |
| Assert | OWN | Test | for, with |
