# Chapter 20: Built-in Services

*"Batteries included."*

---

## 20.1 Available Services

ARO provides six built-in services that handle common infrastructure concerns: an HTTP server for serving web requests, an HTTP client for making outbound requests, a file system service for reading and writing files, a socket server and a socket client for TCP communication, and a Git service backed by libgit2 (Chapter 48).

These services are available without additional configuration or dependencies. When you need to serve HTTP requests, you start the HTTP server. When you need to make outbound API calls, you use the HTTP client. When you need to read configuration files or write data, you use the file system service. When you need low-level TCP communication, you use the socket services.

Each service follows the same pattern of interaction. You start or configure the service using an action, you interact with it through subsequent actions, and you stop it during shutdown. Services that produce events—file changes, socket messages—trigger event handlers that you define.

The services are designed to be sufficient for most application needs while remaining simple. If you need more specialized functionality, you can create custom actions that wrap specialized libraries.

---

<div style="text-align: center; margin: 2em 0;">
<svg xmlns="http://www.w3.org/2000/svg" width="520" height="220" font-family="sans-serif">
  <!-- ARO Runtime hub (center) -->
  <rect x="195" y="85" width="130" height="50" rx="4" fill="#1f2937" stroke="#1f2937" stroke-width="2"/>
  <text x="260" y="106" text-anchor="middle" font-size="11" fill="#ffffff" font-weight="bold">ARO Runtime</text>
  <text x="260" y="122" text-anchor="middle" font-size="9" fill="#ffffff">EventBus · Services</text>

  <!-- HTTP Server (top-left) -->
  <rect x="20" y="20" width="150" height="52" rx="4" fill="#e0e7ff" stroke="#6366f1" stroke-width="2"/>
  <text x="95" y="40" text-anchor="middle" font-size="11" fill="#4338ca" font-weight="bold">HTTP Server</text>
  <text x="95" y="57" text-anchor="middle" font-size="9" fill="#4338ca">Listen the &lt;http-server&gt;</text>

  <!-- HTTP Client (top-right) -->
  <rect x="350" y="20" width="150" height="52" rx="4" fill="#d1fae5" stroke="#22c55e" stroke-width="2"/>
  <text x="425" y="40" text-anchor="middle" font-size="11" fill="#166534" font-weight="bold">HTTP Client</text>
  <text x="425" y="57" text-anchor="middle" font-size="9" fill="#166534">Fetch the &lt;response&gt;</text>

  <!-- File System (bottom-left) -->
  <rect x="20" y="148" width="150" height="52" rx="4" fill="#fef3c7" stroke="#f59e0b" stroke-width="2"/>
  <text x="95" y="168" text-anchor="middle" font-size="11" fill="#92400e" font-weight="bold">File System</text>
  <text x="95" y="185" text-anchor="middle" font-size="9" fill="#92400e">Read / Write / Stat</text>

  <!-- Sockets (bottom-right) -->
  <rect x="350" y="148" width="150" height="52" rx="4" fill="#fee2e2" stroke="#ef4444" stroke-width="2"/>
  <text x="425" y="168" text-anchor="middle" font-size="11" fill="#991b1b" font-weight="bold">Sockets</text>
  <text x="425" y="185" text-anchor="middle" font-size="9" fill="#991b1b">Connect / Send / Listen</text>

  <!-- Lines: HTTP Server → hub -->
  <line x1="170" y1="46" x2="195" y2="100" stroke="#9ca3af" stroke-width="1.5"/>
  <polygon points="195,100 189,90 198,91" fill="#9ca3af"/>

  <!-- Lines: HTTP Client → hub -->
  <line x1="350" y1="46" x2="325" y2="100" stroke="#9ca3af" stroke-width="1.5"/>
  <polygon points="325,100 326,89 334,91" fill="#9ca3af"/>

  <!-- Lines: File System → hub -->
  <line x1="170" y1="174" x2="195" y2="118" stroke="#9ca3af" stroke-width="1.5"/>
  <polygon points="195,118 189,128 198,127" fill="#9ca3af"/>

  <!-- Lines: Sockets → hub -->
  <line x1="350" y1="174" x2="325" y2="118" stroke="#9ca3af" stroke-width="1.5"/>
  <polygon points="325,118 326,129 334,127" fill="#9ca3af"/>
</svg>
</div>

## 20.2 HTTP Server

The HTTP server handles incoming HTTP requests based on your OpenAPI specification. It provides a production-capable server built on SwiftNIO that efficiently handles concurrent connections.

Starting the server is a single statement that tells the runtime to load the OpenAPI specification, configure routes, and begin listening for connections. The server typically starts during Application-Start and runs until shutdown. Without the Keepalive action, the application would start the server and immediately exit.

You can configure the port on which the server listens. The default is typically port 8080, but you can specify any available port. You can also specify a host address to control which network interfaces accept connections—binding to "0.0.0.0" accepts connections from any interface, while binding to "127.0.0.1" accepts only local connections.

Additional configuration options control request validation, timeout behavior, maximum body size, and CORS settings. Validation tells the server to check incoming requests against the OpenAPI schemas before routing them to handlers. Timeout settings control how long requests can run. CORS settings control cross-origin access for browser-based clients.

Stopping the server during shutdown allows it to complete in-flight requests gracefully. The server stops accepting new connections, waits for existing requests to complete, and then releases resources.

---

## 20.3 HTTP Client

The HTTP client makes outbound HTTP requests to external services. It provides a high-performance client built on AsyncHTTPClient that handles connection pooling, timeouts, and retries.

Simple GET requests use the Fetch action with a URL. The action makes the request, waits for the response, and binds the result. You can then extract the response body, status code, and headers.

POST, PUT, DELETE, and other methods use the Send action with method, body, and header configuration. The body is serialized as JSON by default. Headers can include authentication tokens, content type specifications, and other metadata.

The client supports various configuration options. Timeout settings control how long to wait for a response. Retry settings enable automatic retry on transient failures. Follow redirect settings control whether redirects are followed automatically.

Error handling follows the same happy path philosophy as other ARO operations. If a request fails—connection refused, timeout, server error—the runtime generates an appropriate error message. You do not write explicit error handling for HTTP failures.

---

## 20.4 File System Service

The file system service provides comprehensive operations for reading, writing, and managing files and directories. It handles the mechanics of file I/O while you focus on what data to read or write.

### Reading Files

Reading files uses the Read action with a file path. The action reads the file contents and binds them to a result. For JSON files, the content is parsed into a structured object. For text files, the content is a string. The path can be relative to the application directory or absolute.

```aro
Read the <content> from the <file: "./README.md">.
Read the <config: JSON> from the <file: "./config.json">.
Read the <image: bytes> from the <file: "./logo.png">.
```

### Writing Files

Writing files uses the Write action with data and a path. The action serializes the data and writes it to the specified location. Parent directories are created automatically if they do not exist.

```aro
Write the <report> to the <file: "./output/report.txt">.
Write the <data: JSON> to the <file: "./export.json">.
```

### Appending to Files

The Append action adds content to the end of an existing file, creating the file if it does not exist.

```aro
Append the <log-line> to the <file: "./logs/app.log">.
```

### Checking File Existence

The Exists action checks whether a file or directory exists at a given path.

```aro
Exists the <found> for the <file: "./config.json">.
Log "Config not found!" to the <console> when <found> is false.
```

### Getting File Information

The Stat action retrieves detailed metadata about a file or directory, including size, modification dates, and permissions.

```aro
Stat the <info> for the <file: "./document.pdf">.
Log <info: size> to the <console>.
Log <info: modified> to the <console>.
```

The result contains: name, path, size (bytes), isFile, isDirectory, created, modified, accessed, and permissions.

### Listing Directory Contents

The List action retrieves the contents of a directory. You can filter by glob pattern and list recursively.

```aro
(* List all files in a directory *)
Create the <uploads-path> with "./uploads".
List the <entries> from the <directory: uploads-path>.

(* Filter with a glob pattern *)
Create the <src-path> with "./src".
List the <aro-files> from the <directory: src-path> matching "*.aro".

(* List recursively *)
Create the <project-path> with "./project".
List the <all-files> from the <directory: project-path> recursively.

(* Both at once *)
List the <all-tests> from the <directory: project-path> matching "*_test.aro" recursively.
```

Each entry contains: name, path, size, isFile, isDirectory, and modified.

The glob is `fnmatch(3)` — `*`, `?`, `[a-z]` — matched against the entry
name and case-sensitively. It is anchored, so `"*.csv"` keeps `a.csv` and
rejects `report.csvx`; a `Filter … contains ".csv"` afterwards would keep
both. It filters directories as well as files.

### Creating Directories

The CreateDirectory action creates a directory, including any necessary parent directories.

```aro
Make the <output-dir> to the <path: "./output/reports/2024">.
```

### Copying Files and Directories

The Copy action copies a file or directory to a new location. Directory copies are recursive by default.

```aro
Copy the <file: "./template.txt"> to the <destination: "./copy.txt">.
Copy the <directory: "./src"> to the <destination: "./backup/src">.
```

### Moving and Renaming

The Move action moves or renames a file or directory.

```aro
Move the <file: "./draft.txt"> to the <destination: "./final.txt">.
Move the <file: "./inbox/report.pdf"> to the <destination: "./archive/report.pdf">.
```

### Deleting Files

The Delete action removes a file from the file system.

```aro
Delete the <removed> from the <file: "./temp/cache.json">.
```

### File Watching

File watching monitors a directory for changes and emits events when files are created, modified, or deleted. You start watching during Application-Start by specifying the directory to monitor. When changes occur, the runtime emits File Event events that your handlers can process. This is useful for applications that need to react to external file changes—configuration reloading, data import, file synchronization.

```aro
Start the <file-monitor> with "./data".
```

File handlers are the one place in ARO where the **feature name** carries routing information rather than just documentation. The business activity `File Event Handler` says "this reacts to the file monitor"; which of the three events it subscribes to is taken from the feature name, which must contain `created`, `modified`, or `deleted` (case-insensitive):

```aro
(Handle File Created: File Event Handler)  { ... }   (* FileCreated  *)
(Handle File Modified: File Event Handler) { ... }   (* FileModified *)
(Handle File Deleted: File Event Handler)  { ... }   (* FileDeleted  *)
```

A `File Event Handler` whose name contains none of the three words receives all three, and `<event: kind>` says which one arrived:

```aro
(Record Drop: File Event Handler) {
    Extract the <path> from the <event: path>.
    Extract the <kind> from the <event: kind>.
    Log <kind> ++ " " ++ <path> to the <console>.
    Return an <OK: status> for the <drop>.
}
```

One `Write` into a watched directory runs a handler **once**, and the path it receives is the file that was written. ARO's `Write` is atomic — it writes a temporary file and renames it into place — and the platform reports several events for that, but the runtime waits for the directory to settle (about 300 ms) and reports what actually changed: `created` for a new file, `modified` for one that was already there. `Examples/FileDropOnce` counts the runs to show it.

### Cross-Platform Behavior

File operations work consistently across macOS, Linux, and Windows. Path separators use `/` in ARO code and are translated appropriately for each platform. Hidden files (those starting with `.` on Unix or with the hidden attribute on Windows) are included in listings by default.

---

## 20.5 Socket Services

The socket server and client provide low-level TCP communication for applications that need more control than HTTP offers or that need to communicate using custom protocols.

The socket server listens for incoming TCP connections on a specified port. When clients connect and send data, the runtime emits Socket Event events. Your handlers receive the client identifier and the data, and can send responses back to specific clients or broadcast to all connected clients.

The socket client connects to remote TCP servers. You establish a connection, send data, receive responses, and close the connection when done. This is useful for communicating with services that use custom TCP protocols.

Socket communication is lower level than HTTP. You are responsible for message framing, serialization, and protocol handling. The services provide the transport; you provide the protocol logic.

For most web applications, HTTP is the appropriate choice. Use sockets when you need persistent connections, when you need to implement a specific protocol, or when HTTP overhead is unacceptable for your performance requirements.

---

## 20.6 Service Lifecycle

Services have a lifecycle that mirrors the application lifecycle. They start during Application-Start, run during the application's lifetime, and stop during Application-End.

Starting services is typically one of the first things you do during startup. You start the HTTP server to begin accepting requests. You start file monitoring to begin watching for changes. You start socket servers to begin accepting connections.

After starting services, you use the Keepalive action to keep the application running. Without it, the application would complete the startup sequence and exit. Keepalive blocks until a shutdown signal arrives, allowing services to process events.

When shutdown occurs, you stop services in your Application-End handler. Stopping in reverse order of starting is a common practice—resources started last are often dependencies of resources started first, so they should be stopped first.

The error shutdown handler (Application-End: Error) should also stop services, attempting best-effort cleanup even when an error has occurred. Services might be in inconsistent states, so cleanup should be defensive.

---

## 20.7 Service Configuration

Services accept configuration options that control their behavior. These options are passed when starting or using the service.

HTTP server configuration includes port and host for network binding, validation for request checking, timeout for request duration limits, body size limits, and CORS settings for browser access control. These options shape how the server behaves and what requests it accepts.

HTTP client configuration includes timeout for response waiting, retry for transient failure recovery, and redirect handling. These options affect outbound request behavior.

File system configuration includes encoding for text handling and directory creation settings. These options affect how files are read and written.

Configuration can be hardcoded in your ARO statements or loaded from external files during startup. Loading from external files allows configuration to vary between environments without code changes.

---

## 20.8 Practical Example: Services in Action

Here is a complete example demonstrating multiple built-in services working together. This application watches a directory for configuration changes and uses the HTTP client to report them to an external monitoring service.

```aro
(* Config Monitor - Watch files and report changes via HTTP *)

(Application-Start: Config Monitor) {
    Log "Starting configuration monitor..." to the <console>.

    (* Load the monitoring endpoint from environment or config *)
    Create the <webhook-url> with "https://monitoring.example.com/webhook".

    (* Start watching the config directory *)
    Start the <file-monitor> with "./config".

    Log "Watching ./config for changes..." to the <console>.

    (* Keep running until shutdown signal *)
    Keepalive the <application> for the <events>.

    Return an <OK: status> for the <startup>.
}

(* The name must say which file event this handles — see 20.4 *)
(Report Modified Config: File Event Handler) {
    (* Extract the changed file path *)
    Extract the <path> from the <event: path>.

    Log "Config changed:" to the <console>.
    Log <path> to the <console>.

    (* Build notification payload *)
    Create the <notification> with {
        file: <path>,
        timestamp: "now"
    }.

    (* Send to monitoring webhook *)
    Send <notification> to the <webhook-url>.

    Log "Change reported to monitoring service." to the <console>.

    Return an <OK: status> for the <event>.
}

(Application-End: Success) {
    Log "Config monitor stopped." to the <console>.
    Return an <OK: status> for the <shutdown>.
}
```

This example shows:

- **File system service**: `Start the <file-monitor> with "./config"` begins monitoring the directory
- **HTTP client**: The `Send` action posts change notifications to an external webhook
- **Lifecycle management**: `Keepalive` keeps the app running, `Application-End` provides graceful shutdown
- **Event handling**: the handler's name contains "Modified", so it receives file-modification events

> **See also:** `Examples/FileWatcher` and `Examples/HTTPClient` for standalone examples of each service.

---

## 20.9 Best Practices

Start all services during Application-Start. Centralizing service startup in one place makes it clear what your application depends on and ensures consistent initialization order.

Stop all services during Application-End. Both success and error handlers should attempt to stop services, releasing resources cleanly. The error handler should be defensive because resources might be in inconsistent states.

Use Keepalive for any application that runs services. Without it, the application starts services and immediately exits. The Keepalive action keeps the application running to process incoming events.

Handle service errors through event handlers when appropriate. Some services emit error events that you can handle to log failures, attempt recovery, or alert operators. The happy path philosophy applies, but observability is still important.

Configure services appropriately for your environment. Development might use permissive CORS settings and verbose logging. Production might use restrictive settings and minimal logging. Load configuration from environment-specific files rather than hardcoding.

---

*Next: Chapter 21 — Format-Aware I/O*
