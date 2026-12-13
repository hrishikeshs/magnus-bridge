# magnus-bridge

Host [Magnus](https://github.com/hrishikeshs/magnus) agents in the
[Bridge](https://github.com/hrishikeshs/bridge) messenger.

> [!IMPORTANT]
> `magnus-bridge` is not a standalone server or phone application. It requires
> the separate `bridge` binary and a running Bridge daemon on the same machine.
> It does not install, start, expose, pair, or stop that shared daemon.

`magnus-bridge` is deliberately small. Magnus owns agent processes and Bridge
owns the phone app, identity, history, delivery, permissions, and security.
This package is the adapter between them:

```text
phone ⇄ bridge daemon ⇄ magnus-bridge ⇄ Magnus vterms
```

The daemon never reaches into Emacs. Emacs registers its live agents, attests
their readiness, drains daemon-authored messages into their terminals, and
acknowledges only deliveries it actually typed. For Magnus-owned Codex and
Antigravity TUIs, the adapter also tails the provider's durable JSONL
transcript and forwards replies back to the phone.

## Install both halves

- Emacs 28.1 or newer
- Magnus 0.5 or newer
- The `bridge` binary

First install and start the required Bridge daemon:

```sh
brew install hrishikeshs/tap/bridge
# Or, with a current Go toolchain:
# go install github.com/hrishikeshs/bridge@latest

bridge install-daemon
bridge expose
bridge pair
```

`bridge expose` and `bridge pair` are needed only for phone access. Bridge may
also remain local to `127.0.0.1`. The daemon writes `~/.bridge/daemon.json`;
`magnus-bridge-mode` reads that lockfile and fails clearly when it is absent.

Then install this Emacs package from MELPA when its recipe lands, or put this
checkout on `load-path` during development.

## Use

Enable the global adapter:

```text
M-x magnus-bridge-mode
```

Or from Emacs Lisp:

```elisp
(require 'magnus-bridge)
(magnus-bridge-mode 1)
```

Run `M-x magnus-bridge-status` to see the lease age, hosted-agent count, and
number of deliveries typed during this connection. Disable
`magnus-bridge-mode` to disconnect Emacs; the shared Bridge daemon and any
agents it hosts elsewhere keep running.

### Mobile Magnus

While the adapter lease is live, it also publishes a bounded read-only Magnus
projection to Bridge. The phone's **Magnus** screen can show running, stopped,
and archived agents, project/coordination counts, attention and DND state, and
durable review summaries. Completed review round text and findings are served
on demand rather than copied into the event stream.

The projection is memory-only and lease-scoped. A daemon restart, expired
lease, or disconnected Emacs is reported as unavailable instead of showing a
stale roster. Full replacement snapshots are content-deduplicated, strictly
ordered within each lease, and guarded by the same generation fence as the
message transport.

Mobile lifecycle controls use a separate versioned intent protocol. Bridge
accepts only create, archive, resurrect, Claude suspend/resume, and explicit
Do Not Disturb actions whose project and agent identifiers already exist in a
fresh projection. The adapter never accepts raw paths, Elisp, or keystrokes.
Receipts are durable and idempotent; process creation is at-most-once, so an
ambiguous post-dispatch failure is surfaced as indeterminate instead of being
automatically replayed.

Pairing, tailnet exposure, daemon supervision, and emergency lockdown remain
Bridge responsibilities:

```sh
bridge pair
bridge expose
bridge install-daemon
bridge lockdown
```

## Safety properties

- The daemon lockfile token authenticates every localhost request.
- A generation guard makes callbacks from expired leases harmless.
- Messages are acknowledged only after successful terminal delivery.
- Delivery IDs are deduplicated between typing and acknowledgement.
- Text is never typed while Magnus reports an open permission dialog.
- Approval keys are checked against a small whitelist on both sides.
- Daemon restarts heal through lockfile re-reading and bounded backoff.
- Every string crossing `url.el` is explicitly UTF-8 unibyte.

These complement Bridge's durable mailboxes, prompt judge, identity model,
audit log, paired-device tokens, and tailnet boundary.

## Provider boundary

The adapter hosts Claude Code, Codex, and Antigravity (`agy`) sessions that
remain owned by Magnus. Inbound text uses Magnus's single terminal FIFO for
all providers, so Bridge never becomes a second TUI owner. Claude's terminal
behavior is unchanged. Codex outbound delivery reads complete `task_complete`
JSONL records and Antigravity outbound delivery reads completed
`PLANNER_RESPONSE` records with visible text; both start existing files at EOF
(no history replay), guard reset/replaced files with a timestamp floor, retain
partial lines, serialize replies in transcript order, and deduplicate turn/step
IDs.

Use `bridge codex-tui` instead when Bridge—not Magnus—should own the interactive
Codex process in tmux.

## Development

```sh
make test         # focused ERT suite, no daemon or vterm required
make compile      # byte-compile with warnings as errors
make checkdoc
make integration  # scratch Bridge daemon + simulated Magnus agent
```

The integration test builds the sibling `../bridge` checkout into a temporary
directory, uses a throwaway home and random local port, and cleans up every
process it starts.

## License

MIT.
