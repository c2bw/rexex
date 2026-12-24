# Threat model

RexEx protects the integrity of requests and resources inside an application
that trusts its BEAM processes, selected Rex endpoints, and local principal.
Terminal output and file bytes may contain secrets. Rex and shell commands can
act with the privileges of the Rex server account. The application decides
which callers can use typed operations and the raw RPC escape hatch.

| Boundary | Assumption | Controls and residual risk |
| --- | --- | --- |
| BEAM process | The host application controls code in its VM | OTP monitors, scoped resource handles, admission bounds, and redacted status constrain accidental cross-use or overload. Privileged tracing, direct ETS access, and direct process messages bypass SDK protections. |
| Local Unix socket | The path and its parent directories are controlled by the intended user or service | The SDK connects to the selected filesystem socket. Filesystem ownership and permissions are the local trust boundary. A user who can replace the endpoint or impersonate the Rex process can supply arbitrary replies. |
| Caller-managed Unix bridge | The application authenticates, encrypts and authorizes the upstream channel and restricts access to the local path | The experimental expected Rex host ID check gates control use and can catch a misrouted bridge. The ID is a server assertion. Data channels are disabled unless the caller passes `data: true`. They use the same socket path and Rex tickets but do not repeat the host ID check. Native remote authentication remains unsupported. |
| WebSocket and API | Endpoints may be faulty or send malformed data | HTTP headers and frames are bounded, socket reads use active-once backpressure, and invalid messages close the connection. Request deadlines, subscription limits, and outcome reporting constrain failure and ambiguity. A malicious server can sustain traffic or lie about resources. |
| Loopback relay | Processes able to reach the listener may reach the selected service through Rex | The SDK binds IPv4 loopback, caps relay concurrency, and activates only after the caller takes ownership. Exposing a service to other local processes is a deployment decision. Remote host and destination policy depend on the trusted server. |
| File download | The application authorizes source selection and controls the destination directory | Downloads stage under a private directory and publish through a no-overwrite hard link after frame, length, and optional hash checks. File ownership and directory checks assume the local principal and root are trusted. A supplied hash authenticates content only if the expected digest came from a trusted source. |

Resume tokens are transient and wrapped for inspection. Formatted OTP process status
omits request payloads, buffers, socket state, and credentials. Privileged
OTP diagnostics such as `:sys.log`, tracing, and direct state inspection
can capture raw messages or state and must be treated as sensitive. Events,
terminal stream messages, download bytes, and native server error details
are application data and may contain sensitive material. Keep them out of
logs and crash report attachments. Treat terminal escape sequences as
untrusted input when rendering outside a terminal.
