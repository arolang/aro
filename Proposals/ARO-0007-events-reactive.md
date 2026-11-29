# ARO-0007: Events and Reactive Systems

* Proposal: ARO-0007
* Author: ARO Language Team
* Status: **Implemented**
* Requires: ARO-0001, ARO-0005
* See also: ARO-0088 (Concurrency Model) — dispatch strategies, handler concurrency, quiescence

## Abstract

This proposal defines event-driven architecture in ARO, including event emission, event handlers, state objects, repositories, and repository observers. Events enable loose coupling between feature sets while maintaining the simplicity of sequential code.

## Philosophy

Business processes are naturally event-driven:

- **"When an order is placed, send a confirmation email"**
- **"When a payment is received, update the order status"**
- **"When inventory changes, notify the warehouse"**

ARO embraces this natural model. Feature sets emit events; other feature sets react to them. No complex pub/sub infrastructure. No callback hell. Just simple, declarative event handling.

---

## 1. Event Emission

### 1.1 Syntax

Emit an event with data:

```aro
Emit a <EventType: event> with <data>.
```

Or emit with an inline object:

```aro
Emit a <UserCreated: event> with { email: <email>, name: <name> }.
```

### 1.2 Event Naming Conventions

Event types follow these conventions:

| Pattern | Example | Usage |
|---------|---------|-------|
| `EntityAction` | `UserCreated`, `OrderPlaced` | Entity lifecycle events |
| `ActionCompleted` | `PaymentProcessed`, `EmailSent` | Completion events |
| `ActionFailed` | `PaymentFailed`, `ValidationFailed` | Failure events |

### 1.3 Example

```aro
(createUser: User API) {
    Extract the <data> from the <request: body>.
    Create the <user> with <data>.
    Store the <user> into the <user-repository>.

    (* Emit event - handlers subscribe by event type *)
    Emit a <UserCreated: event> with <user>.

    Return a <Created: status> with <user>.
}

(updateEmail: User API) {
    Extract the <userId> from the <pathParameters: id>.
    Extract the <newEmail> from the <request: body>.
    Retrieve the <user> from the <user-repository> where <id> is <userId>.

    Create the <oldEmail> with <user: email>.
    Update the <user: email> with <newEmail>.
    Store the <user> into the <user-repository>.

    (* Emit with inline object *)
    Emit a <UserEmailChanged: event> with {
        userId: <userId>,
        oldEmail: <oldEmail>,
        newEmail: <newEmail>
    }.

    Return an <OK: status> with <user>.
}
```

---

## 2. Event Handlers

### 2.1 Handler Pattern

Feature sets receive events using the `Handler` business activity pattern:

```
(Feature Name: EventType Handler)
```

The handler receives event data in the `<event>` variable:

```aro
(Send Welcome Email: UserCreated Handler) {
    Extract the <user> from the <event: user>.
    Extract the <email> from the <user: email>.
    Extract the <name> from the <user: name>.

    Send the <welcome-email> to the <email> with {
        subject: "Welcome!",
        body: "Hello ${<name>}, welcome to our service!"
    }.

    Return an <OK: status> for the <notification>.
}
```

### 2.2 Multiple Handlers

Multiple handlers can subscribe to the same event type:

```aro
(* All three handlers execute when OrderCreated is emitted *)

(Send Order Confirmation: OrderCreated Handler) {
    Extract the <order> from the <event: order>.
    Send the <email> to the <order: email>.
    Return an <OK: status> for the <confirmation>.
}

(Update Inventory: OrderCreated Handler) {
    Extract the <order> from the <event: order>.
    Extract the <items> from the <order: items>.
    for each <item> in <items> {
        Compute the <remaining> from <item: stock> - <item: quantity>.
        Update the <item> with { stock: <remaining> }.
    }
    Return an <OK: status> for the <inventory>.
}

(Track Revenue: OrderCreated Handler) {
    Extract the <order> from the <event: order>.
    Extract the <amount> from the <order: total>.
    Retrieve the <revenue-so-far> from the <revenue-repository: last>.
    Compute the <daily-revenue> from <revenue-so-far> + <amount>.
    Store the <daily-revenue> into the <revenue-repository>.
    Return an <OK: status> for the <analytics>.
}
```

### 2.3 Event Context Variables

Inside a handler, the `<event>` variable provides access to event data:

| Variable | Description |
|----------|-------------|
| `<event>` | The full event object |
| `<event: fieldName>` | Access specific field from event payload |

### 2.4 NotificationSent Event Handler

When the `<Notify>`, `<Alert>`, or `<Signal>` actions are executed, the runtime automatically emits a `NotificationSentEvent`. Feature sets can subscribe to these events using the `NotificationSent Handler` pattern:

```aro
(Log All Notifications: NotificationSent Handler) {
    Extract the <message> from the <event: message>.
    Extract the <recipient> from the <event: recipient>.
    Extract the <type> from the <event: type>.

    Log "Notification [${type}]: ${message} -> ${recipient}" to the <console>.

    Return an <OK: status> for the <logging>.
}
```

**Event Payload:**

| Field | Description |
|-------|-------------|
| `message` | The notification message content |
| `recipient` | Target of the notification |
| `type` | One of: "notify", "alert", or "signal" |
| `timestamp` | When the notification was sent |

This enables centralized notification logging, analytics, or forwarding to external notification services.

---

## 3. State-Guarded Handlers

Event handlers can filter events based on payload field values. Guards are specified using angle bracket syntax after "Handler".

### 3.1 Basic Guard Syntax

```aro
(* Only handle OrderUpdated when status is "paid" *)
(Process Payment: OrderUpdated Handler<status:paid>) {
    Extract the <order> from the <event: order>.
    Send the <payment-request> to the <payment-gateway> with <order>.
    Return an <OK: status> for the <processing>.
}
```

### 3.2 OR Logic with Comma

Multiple values for the same field are separated by commas:

```aro
(* Handle when status is paid OR shipped *)
(Track Fulfillment: OrderUpdated Handler<status:paid,shipped>) {
    Extract the <order> from the <event: order>.
    Log "Fulfillment update" to the <console>.
    Return an <OK: status> for the <tracking>.
}
```

### 3.3 AND Logic with Semicolon

Multiple conditions use semicolon for AND logic:

```aro
(* Only handle premium customers with delivered orders *)
(VIP Notification: OrderUpdated Handler<status:delivered;tier:premium>) {
    Extract the <order> from the <event: order>.
    Send the <vip-reward> to the <order: email>.
    Return an <OK: status> for the <notification>.
}
```

### 3.4 Nested Field Access

Use dot notation for nested fields:

```aro
(* Access nested user.status field *)
(Handle Active Users: UserUpdated Handler<user.status:active>) {
    Extract the <user> from the <event: user>.
    Return an <OK: status> for the <handling>.
}
```

### 3.5 Guard Semantics

- Guards are evaluated **before** handler execution
- All guards must match for the handler to execute (AND logic across guards)
- Field values are compared case-insensitively
- Non-matching events are silently skipped

### 3.6 Deduplication with `dedupe`

A handler that may be told the same thing twice declares the payload field that
identifies an event. The first event carrying a given value runs the handler;
later events carrying the same value are skipped.

```aro
(* Each URL is crawled once, however many pages link to it *)
(Crawl Page: CrawlPage Handler<dedupe:url>) {
    Extract the <url> from the <event: url>.
    Fetch the <page> from <url>.
    Extract the <links> from the <page: links>.

    for each <link> in <links> {
        Emit a <CrawlPage: event> with { url: <link>, base: <base> }.
    }

    Return an <OK: status> for the <crawl>.
}
```

- `dedupe` is a **declaration**, not a comparison, and can be combined with
  state guards: `Handler<status:new;dedupe:url>`
- The field is resolved in the event payload, one level down into a nested
  object, or by dotted path — so it finds `url` whether the emitter spread an
  object literal or wrapped a named variable
- An event whose payload does not carry the field has no identity and is never
  skipped
- The store belongs to the handler and holds the most recent **100 000**
  identities, evicting oldest-first, so an endless stream cannot exhaust memory
- To remember more than that, or to revisit deliberately, keep visited state in
  a repository instead

Deduplication is opt-in. Before this section existed, the runtime applied it to
one hard-coded event name (`CrawlPage`) and only when the payload happened to be
keyed `data` — no other event could ask for it, the compiled runtime did not do
it at all, and the documented emit shape never triggered it (GitLab #727).

---

## 4. State Objects

Many business processes are naturally state machines:

- **Order Lifecycle**: draft -> placed -> paid -> shipped -> delivered
- **User Onboarding**: registered -> verified -> active
- **Approval Workflows**: pending -> approved/rejected

ARO handles state transitions using OpenAPI enums and the `<Accept>` action.

### 4.1 Defining States in OpenAPI

States are defined as string enums in `openapi.yaml`:

```yaml
# openapi.yaml
openapi: 3.0.3
info:
  title: Order API
  version: 1.0.0

components:
  schemas:
    OrderStatus:
      type: string
      enum:
        - draft
        - placed
        - paid
        - shipped
        - delivered
        - cancelled

    Order:
      type: object
      properties:
        id:
          type: string
        status:
          $ref: '#/components/schemas/OrderStatus'
        customerId:
          type: string
      required:
        - id
        - status
```

This enum is **normative, and checked before the program runs**. Both halves
of a transition name must be members of it; a state that is not declared is a
build error, reported by `aro check`, `aro run` and `aro build`
(GitLab #507). Without
it the set of states was implicitly "whatever transition names the code
happened to spell", so `draft_to_teleported` compiled, ran, and left the order
in a state no contract had ever heard of.

What the enum declares is the **set of states**, not the set of edges. It says
`shipped` exists; it does not say that only `paid` may reach it. Whether a
particular move is allowed *from where the entity currently is* stays a
run-time question, answered by the from-state check in §4.3.

Enforcement follows ARO's contract-first rule: opt-in. A project with no
`openapi.yaml` — or an entity whose state property carries no string enum —
is not checked, exactly as it is not given an HTTP server. The contract is
resolved per `Accept` statement by matching the entity against the schema
names (`order`, `orders` and `picked-order` all reach `Order`); failing that,
by the contract's single declaration of that property. If neither identifies
one schema, nothing is checked — an unactionable build error is worse than
none.

### 4.2 The Accept Action

Syntax:

```aro
Accept the <transition: from_to_target> on <object: field>.
```

Where:
- `from` is the expected current state
- `target` is the target state
- `_to_` is the separator between states
- `object: field` is the field being transitioned

Examples:

```aro
(* Transition from draft to placed *)
Accept the <transition: draft_to_placed> on <order: status>.

(* Transition from placed to paid *)
Accept the <transition: placed_to_paid> on <order: status>.

(* Transition from paid to shipped *)
Accept the <transition: paid_to_shipped> on <order: status>.
```

### 4.3 Error Handling

Two checks, at two different times.

**Build time — is this a state at all?** Each half of the transition name is
looked up in the declared enum (§4.1). One that is missing stops the build:

```
main.aro:
  12:17: error: State 'shiped' is not declared by the contract (transition 'paid_to_shiped' on <order: status>)
    hint: Checked against components.schemas.Order.status in openapi.yaml
    hint: Declared states: draft, placed, paid, shipped, delivered, cancelled
    hint: Closest declared state: shipped
    hint: Add 'shiped' to that enum, or transition to a declared state
```

**Run time — is the entity there?** If the current state doesn't match the
expected `from` state:

```
Cannot accept state draft->placed on order: status. Current state is "paid".
```

Both follow ARO's "Code Is The Error Message" philosophy: the diagnostic names
the state, the transition it came out of, the schema it was checked against,
and everything that schema does declare.

### 4.4 Complete State Example

```aro
(placeOrder: Order Management) {
    Extract the <order-id> from the <pathParameters: id>.
    Retrieve the <order> from the <order-repository>.

    (* Accept state transition from draft to placed *)
    Accept the <transition: draft_to_placed> on <order: status>.

    Store the <order> into the <order-repository>.
    Emit an <OrderPlaced: event> with <order>.
    Return an <OK: status> with <order>.
}

(payOrder: Order Management) {
    Extract the <order-id> from the <pathParameters: id>.
    Retrieve the <order> from the <order-repository>.

    (* Must be placed to accept payment *)
    Accept the <transition: placed_to_paid> on <order: status>.

    Store the <order> into the <order-repository>.
    Emit an <OrderPaid: event> with <order>.
    Return an <OK: status> with <order>.
}

(shipOrder: Order Management) {
    Extract the <order-id> from the <pathParameters: id>.
    Retrieve the <order> from the <order-repository>.

    (* Must be paid to ship *)
    Accept the <transition: paid_to_shipped> on <order: status>.

    Store the <order> into the <order-repository>.
    Emit an <OrderShipped: event> with <order>.
    Return an <OK: status> with <order>.
}
```

### 4.5 State Observers

State observers react to state transitions after they occur:

```
(Feature Name: fieldName StateObserver)                       (* All transitions *)
(Feature Name: fieldName StateObserver<from_to_target>)       (* Specific transition *)
```

Examples:

```aro
(* Observe ALL status field transitions *)
(Audit Status Changes: status StateObserver) {
    Extract the <fromState> from the <transition: fromState>.
    Extract the <toState> from the <transition: toState>.
    Extract the <orderId> from the <transition: entityId>.
    Log "Order ${orderId}: ${fromState} -> ${toState}" to the <console>.
    Return an <OK: status> for the <audit>.
}

(* Observe ONLY draft->placed transition *)
(Notify Order Placed: status StateObserver<draft_to_placed>) {
    Extract the <orderId> from the <transition: entityId>.
    Log "Order ${orderId} has been placed!" to the <console>.
    Return an <OK: status> for the <notification>.
}
```

Transition data available to observers:

| Field | Description |
|-------|-------------|
| `transition: fieldName` | Field that transitioned (e.g., "status") |
| `transition: objectName` | Object containing the field (e.g., "order") |
| `transition: fromState` | State before transition |
| `transition: toState` | State after transition |
| `transition: entityId` | Entity ID if available |
| `transition: entity` | Full object after transition |

---

## 5. Repositories

Repositories provide persistent storage that survives across feature set executions. A repository is identified solely by its name, so it is application-global: every feature set that names the same repository reads and writes the same storage.

### 5.1 Repository Definition

A **repository** is a named storage container that:

- Persists for the lifetime of the application
- Is **application-global**, keyed by repository name (not by business activity)
- Is identified by names ending with `-repository`

### 5.2 Naming Convention

Repository names MUST end with `-repository`:

```aro
<message-repository>      (* Valid repository *)
<user-repository>         (* Valid repository *)
<order-repository>        (* Valid repository *)
<messages>                (* NOT a repository - regular variable *)
```

### 5.3 Repository Scoping

Repositories are **application-global**, keyed by their name alone. A
repository is NOT scoped to a business activity: any feature set — in any
business activity — that names `<user-repository>` reads and writes the
same underlying storage. The business activity of the accessing feature set
does not select a separate copy.

```
+-------------------------------------------------------------+
|                    Application Scope                         |
|         (All repositories are keyed by name only)           |
|                                                              |
|   <message-repository>   <user-repository>                  |
|   <order-repository>     <inventory-repository>             |
|                                                              |
|   Any feature set naming a repository shares its storage,   |
|   regardless of business activity:                          |
|                                                              |
|     "Chat API"   postMessage / getMessages                  |
|          \                                                   |
|           +--> <user-repository> <--+                        |
|          /                          \                        |
|     "Order API"  createOrder / getOrders                    |
|                                                              |
+-------------------------------------------------------------+
```

**Practical implication:** because names are the only key, give each
repository a globally-unique, purpose-specific name (e.g.
`<chat-user-repository>` vs `<order-user-repository>`) whenever two parts of
the application must not share storage. Reusing a name anywhere in the
application always targets the same repository.

### 5.4 Store Operation

The `<Store>` action persists data to a repository:

```aro
Store the <data> into the <name-repository>.
```

Behavior:
- If the repository doesn't exist, it's created
- Data is appended to the repository (list semantics)

Syntax variations:
```aro
Store the <user> into the <user-repository>.
Store the <message> into the <message-repository>.
Store the <order> to the <order-repository>.
```

**Inline payload.** A `with` clause supplies the record directly, so a row
that exists only to be stored needs no separate binding (GitLab #515):

```aro
Store the <ticket> into the <ticket-repository> with { id: 1, state: "new" }.
```

The payload *is* the value stored, and the result slot binds the stored
record — the same thing `Store the <stored: ticket> …` binds — so `<ticket>`
is usable afterwards exactly as `Create` then `Store` would have left it,
identity field and all. This is the shape `Emit` has always accepted for its
payload; before #515 the clause parsed, evaluated, and was then ignored, and
the statement failed looking for a variable named after the result.

The payload names the value, so nothing else may:

| Written | Meaning |
|---------|---------|
| `Store the <t> into the <r> with { … }.` | Store the payload, bind it to `<t>` |
| `Store the <t> into the <r>.` | Store the value already bound to `<t>` |
| `Store the <s: t> into the <r>.` | Store `<t>`, bind the stored record to `<s>` |
| `Store the <t> into the <r> with { … }.` where `<t>` is already bound | Error — one value, one name |
| `Store the <s: t> into the <r> with { … }.` | Error — two things name the value |

Both refusals are reported before the write, so a statement that fails leaves
the repository untouched. The already-bound case is ARO's immutability rule
(ARO-0001 §Immutability) and `aro check` reports it without running anything.

A list payload stores one row per element, exactly as a bound list does:

```aro
Store the <rows> into the <audit-repository> with [ { id: 1 }, { id: 2 } ].
```

### 5.5 Retrieve Operation

The `<Retrieve>` action fetches data from a repository:

```aro
Retrieve the <items> from the <name-repository>.
```

Behavior:
- Returns all items stored in the repository
- Returns an empty list if the repository is empty or doesn't exist
- Never throws an error for missing repositories

Filtering:
```aro
Retrieve the <user> from the <user-repository> where <id> is <user-id>.
```

The `where` field may be written either way: `where <id> is <user-id>` and
`where id = <user-id>` parse to the same `WhereClause`
(`AROParser/Parser.swift:1303`), and hyphenated bare names work too
(`where customer-id = <id>`). This document said the bare form was a parse error
until GitLab #831; ARO-0018 §2.0 has the newer and correct account, including
that the relaxation applies **only** to the query `where` clause — the `where`
guarding a `for each` header, a `match` case or a feature-set header is an
ordinary boolean expression and still requires angle brackets around every
variable.

Repository
filtering is **equality-only**: the storage matches rows through an equality
index on the named field, so `where <id> is <user-id>` (or the `=` spelling)
selects rows whose `id` equals `<user-id>`. Range or substring operators
(`>`, `<`, `contains`, `matches`) are not applied by repository storage — use
the query language (ARO-0018) over a retrieved collection for those.

Single-value retrieval:
```aro
(* Last stored value *)
Retrieve the <latest> from the <user-repository: last>.

(* First stored value *)
Retrieve the <oldest> from the <user-repository: first>.

(* By numeric index - 0 = most recent *)
Retrieve the <newest> from the <user-repository: 0>.
```

### 5.6 Repository Example

```aro
(* POST /messages - Store a new message *)
(postMessage: Chat API) {
    Extract the <data> from the <request: body>.
    Extract the <text> from the <data: message>.
    Extract the <author> from the <data: author>.

    Create the <message> with {
        id: <generated-id>,
        text: <text>,
        author: <author>,
        timestamp: now
    }.

    Store the <message> into the <message-repository>.

    Return a <Created: status> with <message>.
}

(* GET /messages - Retrieve all messages *)
(getMessages: Chat API) {
    Retrieve the <messages> from the <message-repository>.
    Return an <OK: status> with { messages: <messages> }.
}

(* GET /messages/{id} - Retrieve single message *)
(getMessage: Chat API) {
    Extract the <id> from the <pathParameters: id>.
    Retrieve the <message> from the <message-repository> where id is <id>.
    Return an <OK: status> with <message>.
}
```

---

## 6. Repository Observers

Repository observers allow feature sets to react automatically to repository changes.

### 6.1 Observer Pattern

Observers are feature sets with business activity pattern `{repository-name} Observer`:

```aro
(Audit Changes: user-repository Observer) {
    Extract the <changeType> from the <event: changeType>.
    Extract the <newValue> from the <event: newValue>.
    Extract the <oldValue> from the <event: oldValue>.

    Log "User repository: ${changeType}" to the <console>.
    Return an <OK: status> for the <audit>.
}
```

### 6.2 Event Payload

When a repository changes, observers receive:

| Field | Type | Description |
|-------|------|-------------|
| `repositoryName` | String | e.g., "user-repository" |
| `changeType` | String | "created", "updated", or "deleted" |
| `entityId` | String? | ID of changed entity (if available) |
| `newValue` | Any? | New value (nil for deletes) |
| `oldValue` | Any? | Previous value (nil for creates) |
| `timestamp` | Date | When the change occurred |

### 6.3 Change Types

Observers are triggered for:

- **created**: New item stored in repository
- **updated**: Existing item modified (matched by id)
- **deleted**: Item removed from repository

```aro
(Handle User Updates: user-repository Observer) {
    Extract the <changeType> from the <event: changeType>.

    (* Only process updates *)
    Compare the <changeType> equals "updated".

    Extract the <oldName> from the <event: oldValue: name>.
    Extract the <newName> from the <event: newValue: name>.

    Log "User renamed from ${oldName} to ${newName}" to the <console>.

    Return an <OK: status> for the <update>.
}
```

### 6.4 Delete Operation

To delete items and trigger observers:

```aro
Delete the <user> from the <user-repository> where <id> is <userId>.
```

The result is a record, so the statement can be *reported on* rather than only
performed (GitLab #866):

| Field | Meaning |
|-------|---------|
| `count` | How many entries were removed. `0` when the `where` matched nothing. |
| `deleted` | The removed entries, as a list. |
| `target` | The result name, for the error path. |
| `success` | `count > 0` — the same question `count` answers, kept for callers that only need the yes/no. |

```aro
Delete the <gone> from the <order-repository> where <status> is "cancelled".
Log "removed ${<gone: count>} orders" to the <console>.

for each <order> in <gone: deleted> {
    Emit an <OrderPurged: event> with { id: <order: id> }.
}
```

`count` is what distinguishes a delete that matched nothing from one that
matched — which nothing in the language could express before, because the
result held a value with no readable fields at all.

`deleted` is always a list, including when exactly one row matched. A result
whose *shape* depends on how many things it found is the trap ARO-0038's
indexing rules exist to avoid, and it would make every reader of a delete
handle two cases.

Deleting without a `where` clears the repository, and `count` is how many
entries it held. It is counted before the clear, because afterwards there is
nothing to count and "cleared 0" would be indistinguishable from "cleared
everything". `deleted` is empty there: a clear does not hold the rows, and
reading a whole repository back in order to report on discarding it would be a
real cost paid for a line of output.

A `where` on a delete keeps exactly one predicate (ARO-0018 §2.2, GitLab #498);
that is deliberate and unrelated to the result shape.

### 6.5 Observer Flow

```
+-------------------------------------------------------------+
|                  Feature Set Execution                       |
+-------------------------------------------------------------+
|                                                              |
|   Store the <user> into the <user-repository>.            |
|                    |                                         |
|                    v                                         |
|   +--------------------------------------------+            |
|   |   RepositoryStorage                         |            |
|   |   - Captures old value (if update)          |            |
|   |   - Stores new value                        |            |
|   +--------------------------------------------+            |
|                    |                                         |
|                    v                                         |
|   +--------------------------------------------+            |
|   |   Emit RepositoryChangedEvent               |            |
|   |   - changeType: created | updated           |            |
|   |   - newValue: stored data                   |            |
|   |   - oldValue: previous data (if any)        |            |
|   +--------------------------------------------+            |
|                    |                                         |
|                    v                                         |
|   +--------------------------------------------+            |
|   |          EventBus                           |            |
|   |   - Routes to matching observers            |            |
|   +--------------------------------------------+            |
|                    |                                         |
|        +-----------+-----------+                             |
|        v                       v                             |
|   +--------------+       +--------------+                    |
|   | Audit Changes|       | Send Email   |                    |
|   |   Observer   |       |   Observer   |                    |
|   +--------------+       +--------------+                    |
|                                                              |
+-------------------------------------------------------------+
```

### 6.6 List Storage with Per-Item Events

When storing a List to a repository, the Store action automatically emits **one event per list item** instead of a single event for the entire list. This enables observers to process each item individually and concurrently.

**Behavior:**
- Single value storage: One `RepositoryChangedEvent` (backward compatible)
- List storage: One `RepositoryChangedEvent` per list item

**Example:**

```aro
(* Store a list of directories *)
Create the <directories> with ["foo", "foo/bar", "baz"].
Store the <directories> into the <directory-repository>.
```

This emits **three** events:
1. Event with `newValue = "foo"`
2. Event with `newValue = "foo/bar"`
3. Event with `newValue = "baz"`

**Observer receives individual items:**

```aro
(Process Directory: directory-repository Observer) {
    (* Extract ONE item - not the entire list *)
    Extract the <dir-path> from the <event: newValue>.

    (* Process this single directory *)
    Make the <created> to the <path: dir-path>.
    Log "Created: ${dir-path}" to the <console>.

    Return an <OK: status> for the <processing>.
}
```

**Benefits:**
1. **No iteration needed**: Application code stores the entire list once
2. **Concurrent processing**: Observers for each item run in parallel
3. **Declarative style**: Focus on what to do with each item, not how to iterate
4. **Event-driven**: Each item triggers the observer pattern independently

**Complete Example:**

```aro
(Application-Start: Batch Processor) {
    (* Collect items to process *)
    Filter the <active-items> from the <all-items>
        where <status> is "active".

    (* Store list - triggers observer for EACH item *)
    Store the <active-items> into the <processing-queue>.

    Keepalive the <application> for the <events>.
    Return an <OK: status> for the <batch>.
}

(Process Item: processing-queue Observer) {
    Extract the <item> from the <event: newValue>.
    (* Process individual item here *)
    Return an <OK: status> for the <item-processing>.
}
```

---

## 7. EventBus Architecture

The EventBus is the central hub for event routing in ARO applications. This section covers routing; for how many handlers run at once, which of the three dispatch strategies a given emission uses, and how the runtime waits for a cascade to drain before shutdown, see ARO-0088 §6.

### 7.1 Event Flow

```
+-------------------------------------------------------------+
|                      EventBus                                |
+-------------------------------------------------------------+
|                                                              |
|  Event Sources:                                              |
|  +-------------+  +-------------+  +-------------+           |
|  | HTTP Routes |  | File Events |  | Socket Data |           |
|  +------+------+  +------+------+  +------+------+           |
|         |                |                |                  |
|         +-------+--------+--------+-------+                  |
|                 |                                            |
|                 v                                            |
|  +------------------------------------------+               |
|  |           Event Router                    |               |
|  |                                           |               |
|  |  Match event to registered handlers:      |               |
|  |  - HTTP operationId -> Feature Set        |               |
|  |  - EventType -> Handler pattern           |               |
|  |  - Repository -> Observer pattern         |               |
|  |  - State change -> StateObserver          |               |
|  +------------------------------------------+               |
|                 |                                            |
|     +-----------+-----------+-----------+                    |
|     v           v           v           v                    |
|  +------+   +------+   +------+   +------+                  |
|  | FS 1 |   | FS 2 |   | FS 3 |   | FS N |                  |
|  +------+   +------+   +------+   +------+                  |
|                                                              |
|  Feature sets execute concurrently                           |
|                                                              |
+-------------------------------------------------------------+
```

### 7.2 Event Matching Rules

| Event Type | Pattern | Example |
|------------|---------|---------|
| HTTP Request | `operationId` from OpenAPI | `(listUsers: User API)` |
| Domain Event | `{EventType} Handler` | `(Send Email: UserCreated Handler)` |
| Guarded Event | `{EventType} Handler<field:value>` | `(Process: Order Handler<status:paid>)` |
| Repository Change | `{repository-name} Observer` | `(Audit: user-repository Observer)` |
| State Transition | `{field} StateObserver` | `(Log: status StateObserver)` |
| Specific Transition | `{field} StateObserver<from_to_target>` | `(Log: status StateObserver<draft_to_placed>)` |
| Notification Sent | `NotificationSent Handler` | `(Log Alert: NotificationSent Handler)` |
| File Change | `File Event Handler` (kind from the name) | `(Handle Drop Created: File Event Handler)` |

A file change is delivered **once per change**: one `Write` into a watched
directory runs a matching `File Event Handler` exactly once, with
`<event: path>` naming the written file and `<event: kind>` saying `created`,
`modified` or `deleted`. The watcher coalesces the platform's raw events
before publishing (ARO-0008 §5.2a, GitLab #914).

### 7.3 Execution Semantics

- Events are dispatched asynchronously to handlers; multiple handlers run
  concurrently and in unspecified order.
- Handlers run in isolation. A failure in one handler does not affect
  the others.
- The emitting feature set does **not** wait for handlers: `Emit` hands the
  event to the bus and continues (ARO-0088 §7). Events are background work,
  and an emitter that blocked on its listeners would take on the latency of
  every handler anyone adds later.
- `Deliver` is the same delivery, awaited — identical statement shape, one
  verb different:

  ```aro
  Emit    a <UserCreated: event> with <user>.    (* continues *)
  Deliver a <UserCreated: event> with <user>.    (* waits *)
  ```

  After a `Deliver` the next statement may rely on side-effects the handlers
  performed (state mutation, repository writes, logs). That is the causality
  guarantee this section used to attach to `Emit`; GitLab #905 moved it to the
  verb that asks for it, after #893 had briefly resolved the contradiction the
  other way.
- Waiting is not ordering. `Deliver` waits for every matching handler and
  orders none of them — see the line above about handlers running
  concurrently.

### 7.4 Lazy Action Execution and Effect Ordering

Action results are produced lazily: most actions return a future that
the next consuming action transparently forces. This is invisible to
ARO code but matters for *effectful* actions whose observable side
effects must happen at a specific point in the program.

**The effect-ordering rule:** every effectful action implicitly forces
its inputs at the call site. Effectful actions are exactly those that
do something the rest of the program can observe — they are listed in
the runtime's force-at-site set:

| Verb | Effect |
|------|--------|
| `Log` | writes to stdout/stderr (or template buffer / file) |
| `Return` | materializes the response value |
| `Throw` | propagates an error |
| `Publish` | exports a concrete value into the global symbol registry |
| `Emit` | delivers a domain event and continues |
| `Deliver` | delivers a domain event and waits for every handler |
| `Compare` / `Validate` / `Accept` | feed an `if` / `when` / state branch |

For these verbs the upstream chain is fully resolved before the verb
runs and the verb's own result is bound eagerly, so subsequent
statements never see the lazy handle. Two concrete consequences:

1. **`Log` reliably orders output.** `Log "starting"` then a slow
   action then `Log "done"` always prints "starting" before "done",
   even though the slow action would otherwise be deferred — `Log`
   forces its inputs at the call site.

2. **`Emit` payload values are lazy across handlers, eager at the
   handler boundary.** The emitter captures the upstream future
   without forcing it; the *first* handler to read a payload field
   forces it once, and the result is memoized for every subsequent
   handler. Handlers therefore see consistent values without paying
   for the work N times when N handlers fire.

Non-effectful actions (`Extract`, `Compute`, `Retrieve`, `Transform`,
…) flow lazy handles through bindings until an effectful action
consumes them. There is no observable difference at the language
level — laziness is an implementation strategy, not a programming
model the user has to think about.

### 7.5 Circular Event Chains

The checker builds a graph from each handled event to the events its handler
publishes — with `Emit` *or* `Deliver`, since `Deliver` is the same delivery,
awaited — and looks for cycles (GitLab #948):

```
  Round Handler ──Emit <Round> when <next> < 5──┐
       ▲                                        │
       └────────────────────────────────────────┘
          guarded link: warning, the loop can end

  Alpha Handler ──Emit <Beta>──▶ Beta Handler ──Deliver <Alpha>──┐
       ▲                                                         │
       └─────────────────────────────────────────────────────────┘
          every link unconditional: error, the loop cannot end
```

| Cycle | Diagnostic |
|-------|------------|
| Every link published unconditionally | **error** — `Circular event chain detected` |
| At least one link published only under a `when` condition | **warning** — the condition is all that ends it |
| A handler in the cycle declares `Handler<dedupe:…>` (§3.6) | none — dedupe ends it |

A link is *guarded* when a `when` decides whether the publishing statement
runs: a guard on the statement itself (`Emit a <Round: event> with … when
<next> < 5.`) or an enclosing `when { … }` block. If a handler publishes the
same event twice, once guarded and once not, the link is unguarded. Loop
bodies and match arms are not guards — a `for each` over a non-empty list
publishes every time.

Unguarded cycles are found first, over the unconditional links alone, so a
bounded cycle sharing a handler with an unbounded one cannot hide it.

The checker does not try to prove the condition becomes false; a round loop
whose counter never moves is still only a warning. That is the reason it is a
warning rather than silence.

---

## 8. Handler Guard vs State Observer

ARO provides two complementary mechanisms for reacting to state:

| Pattern | Syntax | Trigger |
|---------|--------|---------|
| Handler Guard | `EventName Handler<field:value>` | Domain events with matching payload |
| State Observer | `fieldName StateObserver<from_to_target>` | State transitions via Accept action |

### When to Use Each

**Use Handler Guard** when filtering events by current state:

```aro
(* Triggers for any OrderUpdated where status=shipped *)
(Notify Shipped: OrderUpdated Handler<status:shipped>) {
    Extract the <order> from the <event: order>.
    Send the <notification> to the <order: email>.
    Return an <OK: status> for the <notification>.
}
```

**Use State Observer** when reacting to a specific transition:

```aro
(* Triggers only when status transitions from paid to shipped *)
(Track Shipment: status StateObserver<paid_to_shipped>) {
    Extract the <orderId> from the <transition: entityId>.
    Log "Order shipped: ${orderId}" to the <console>.
    Return an <OK: status> for the <orderId>.
}
```

---

## Grammar Extension

```ebnf
(* Event Emission *)
emit_statement = "<Emit>" , article , "<" , event_type , ":" , "event" , ">" ,
                 "with" , ( variable | inline_object ) , "." ;

event_type = identifier ;

(* Event Handler Business Activity *)
handler_activity = event_type , " Handler" , [ state_guard_block ] ;

(* State Guard *)
state_guard_block = "<" , state_guard , { ";" , state_guard } , ">" ;
state_guard = field_path , ":" , value_list ;
field_path = identifier , { "." , identifier } ;
value_list = identifier , { "," , identifier } ;

(* Accept Action *)
accept_statement = "<Accept>" , "the" , "<" , transition_spec , ">" ,
                   "on" , "<" , qualified_noun , ">" , "." ;

transition_spec = "transition" , ":" , state_transition ;
state_transition = identifier , "_to_" , identifier ;

(* State Observer Business Activity *)
state_observer_activity = [ field_name , " " ] , "StateObserver" ,
                          [ "<" , state_transition , ">" ] ;

(* Repository Observer Business Activity *)
repository_observer_activity = repository_name , " Observer" ;
repository_name = identifier , "-repository" ;
```

---

## Summary

| Concept | ARO Approach |
|---------|--------------|
| **Event Emission** | `Emit a <EventType: event> with <data>.` |
| **Event Handler** | `(Name: EventType Handler)` |
| **Guarded Handler** | `(Name: EventType Handler<field:value>)` |
| **Notification Handler** | `(Name: NotificationSent Handler)` |
| **State Definition** | OpenAPI enum |
| **State Transition** | `Accept the <transition: from_to_target>` |
| **State Observer** | `(Name: fieldName StateObserver<transition>)` |
| **Repository** | Names ending with `-repository` |
| **Store** | `Store the <data> into <repo-repository>.` |
| **Retrieve** | `Retrieve the <items> from <repo-repository>.` |
| **Repository Observer** | `(Name: repo-repository Observer)` |
| **Event Routing** | EventBus matches patterns to feature sets |

Write sequential event handlers. Get concurrent execution. No callbacks, no promises, no message queues.
