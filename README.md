# port-check

A small, dependency-free Bash tool that lists every **listening** TCP/UDP port
on a Linux host and maps each one to the **process** and **systemd service**
that owns it.

It is built to stay useful even when the underlying socket tool can't show a
process name (for example, when run without privileges): for any port it can
reach, it resolves the owning systemd unit by reading the process cgroup, and
falls back to showing the working directory for processes that aren't managed by
systemd.

## Why

`ss -tulnp` already lists ports, but:

- it often hides the process name unless you run it as root, and
- it doesn't tell you *which systemd service* a process belongs to.

`port-check` fills both gaps and presents the result as a clean table (or JSON).

## Requirements

- Linux with `/proc`
- One of: `ss` (from `iproute2`, preferred) or `netstat` (from `net-tools`)
- `systemctl` (optional — only used to label systemd-managed services)
- `sudo` (optional — only needed for the `-s` flag)

No other dependencies. Nothing is installed; it's a single script.

## Usage

```bash
./port-check.sh [options]
```

| Option | Description |
| ------ | ----------- |
| `-t`   | Show TCP ports only |
| `-u`   | Show UDP ports only |
| `-j`   | Output JSON instead of a table |
| `-s`   | Re-run socket inspection via `sudo` to reveal processes owned by other users |
| `-h`   | Show help |

### Examples

```bash
# All listening TCP + UDP ports
./port-check.sh

# TCP only
./port-check.sh -t

# Machine-readable JSON (pipe into jq, etc.)
./port-check.sh -j | jq '.[] | select(.proto=="tcp")'

# Reveal processes owned by root/other users (will prompt for a password)
./port-check.sh -s
```

## Example output

> The values below are **illustrative only** — generic service names on a
> fictional host. Your real output reflects whatever is actually listening.

Table:

```
PROTO LOCAL ADDRESS                PORT     UNIT/SERVICE           PID     PROCESS
----- ---------------------------- -------- ---------------------- ------- ---------------------------
tcp   0.0.0.0:22                   22       ssh.service            1023    sshd: /usr/sbin/sshd -D
tcp   127.0.0.1:5432               5432     postgresql.service     2210    postgres
tcp   0.0.0.0:8080                 8080     myapp.service          3344    /usr/bin/node /opt/myapp/server.js
tcp   127.0.0.1:9000               9000     (unmanaged: ~/projects/demo)  4501  node dist/index.js
udp   0.0.0.0:53                   53       systemd-resolved.service 990   /usr/lib/systemd/systemd-resolved
```

JSON (`-j`):

```json
[
  {"proto":"tcp","local_address":"0.0.0.0:22","port":"22","unit":"ssh.service","pid":"1023","process":"sshd: /usr/sbin/sshd -D"},
  {"proto":"tcp","local_address":"0.0.0.0:8080","port":"8080","unit":"myapp.service","pid":"3344","process":"/usr/bin/node /opt/myapp/server.js"}
]
```

## How it works

1. **Enumerate sockets.** Uses `ss -tulnp` (or `netstat` as a fallback) to list
   listening sockets and, where permitted, the owning PID.
2. **Map PID to service.** Reads `/proc/<pid>/cgroup` and takes the *deepest*
   `*.service` entry — the leaf unit that actually owns the process, not an
   ancestor slice like `user@1000.service`.
3. **Handle unmanaged processes.** If a PID has no systemd unit, the process's
   working directory (`/proc/<pid>/cwd`) is shown as `(unmanaged: <path>)` so
   you can still locate where it was started from.
4. **Privilege fallback.** When a socket's PID is hidden (owned by another
   user), the row is still listed with the address/port; use `-s` to re-run the
   inspection under `sudo` and fill in the process details.

Home-directory paths are abbreviated to `~` in the output for readability and
portability.

## Notes & limitations

- Without `-s`, ports owned by other users (commonly root-owned services like
  `sshd` or an MTA) appear without process details. Re-run with `-s`, or run the
  whole script as root, to resolve them.
- Only **listening** sockets are shown; established/outbound connections are out
  of scope by design.
- The cgroup-based unit lookup targets cgroup v2 layouts (the default on modern
  distributions).

## License

MIT
