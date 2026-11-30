# Running xmpp-agent from a Nix flake

What to set so a coding agent answers a human over XMPP, as a NixOS service or a nix-darwin launchd agent. `xmpp-agent` comes from
[`kauki-labs/xmpp-agent-tools`](https://github.com/kauki-labs/xmpp-agent-tools); this page covers only the wiring next to this flake.
The example is [`examples/xmpp-agent/`](../examples/xmpp-agent): `nixos.nix`, `darwin.nix` and a `flake.nix` that wires both. Every
value in it is a placeholder (`chat.example.org`, `/Users/user`); replace each one before you deploy.

| Machine | Role | Module |
|---|---|---|
| NixOS host | runs the agent as a systemd service | `xmpp-agent-tools.nixosModules.xmpp-agent`, with `nixosModules.sandbox` for the account |
| Mac | runs the agent as a launchd user agent | `xmpp-agent-tools.darwinModules.xmpp-agent` |

The input is pinned to the `main` branch of `xmpp-agent-tools` until that repository has a tag. Pin it to a tag then.

## 1. Prerequisites

| What | Why | If missing |
|---|---|---|
| An XMPP server with an account for the agent | the agent logs in as that account | the agent exits 1 at the login |
| The password in a file you create | the module takes a path, never a value | evaluation fails: a store path or a relative path is refused |
| A coding agent that speaks ACP, such as `claude-agent-acp` | `agentCommand` starts it; it is not bundled | the agent starts and stops at once, exit 1 |
| The agent's own model login on that machine | the coding agent calls the model with it | the first prompt fails at the model |

## 2. Create the account and the password file

An operator does this by hand. `xmpp-agent-provision` creates a bot account `bot-<name>` and prints one JSON object on stdout with its `jid`,
a generated `password` (shown once) and its `rooms`. Keep the password out of your shell history and out of the Nix store:

```sh
umask 077
XMPP_DOMAIN=chat.example.org \
XMPP_ADMIN_PASSWORD_FILE=/path/to/admin-password \
xmpp-agent-provision --org-groups org-groups.json add-bot --user agent --group <group> \
  | jq -r .password > /run/secrets/xmpp-agent-password
```

The file must be readable only by the user that runs the agent (mode 0400 or 0600). On NixOS the unit loads it as a systemd credential, so
root may own it.

## 3. NixOS

[`examples/xmpp-agent/nixos.nix`](../examples/xmpp-agent/nixos.nix) imports this flake's `sandbox` module for the account and the harness
config, and sets `services.xmpp-agent`:

| Option | Example | Meaning |
|---|---|---|
| `jid` | `bot-agent@chat.example.org` | the agent's account |
| `passwordFile` | `/run/secrets/xmpp-agent-password` | the file from step 2, outside the Nix store |
| `allowed`, `approvers` | `[ "alice@chat.example.org" ]` | who may talk to the agent, who may approve its tool use |
| `agentCommand` | `/run/current-system/sw/bin/claude-agent-acp` | the coding agent; unset looks `claude-agent-acp` up on the `PATH` |
| `user`, `cwd` | `user`, `/home/user/work` | run as the sandbox account, in its working directory |
| `logPath` | `/home/user/xmpp-agent.log` | the agent's operational log |

The other options (rooms, signing, directory, metrics) are in
[`docs/nix.md`](https://github.com/kauki-labs/xmpp-agent-tools/blob/main/docs/nix.md) of `xmpp-agent-tools`.

## 4. macOS

[`examples/xmpp-agent/darwin.nix`](../examples/xmpp-agent/darwin.nix) sets the same options for a launchd user agent that runs as the
logged-in user. nix-darwin applies a per-user launchd agent to `system.primaryUser`, so set it to your user name (the example does, with
`system.stateVersion`); evaluation fails without it. The plist holds paths only. `outputPath` collects the process's stdout and stderr, for start-up errors.

## 5. Model login

The coding agent needs its own login on the machine that runs it; no key goes in this repository. Log in once as the user that runs the
service (on NixOS the `user` from step 3, on macOS you), with the agent's own login command. The login stays in that user's home.

## 6. Check it

1. Build the configuration. `nix flake check` evaluates both example configurations and runs `xmpp-agent --check-config` on the file each
   one renders.
2. On the machine, run `xmpp-agent --check-config --config <rendered file>` with `XAT_PASSWORD_FILE` set to your file. It prints `config ok`
   and exits 0. A bad option exits 2 and names the key.
3. Start the service, send the agent a message from an `allowed` JID and send `/status`. A client that keeps slash commands for itself
   (Gajim) needs `!status` or `//status`.

## 7. Stop it

NixOS: `systemctl stop xmpp-agent`. macOS: `launchctl bootout gui/$(id -u)/org.nixos.xmpp-agent` (the label nix-darwin gives the agent; check
`launchctl list | grep xmpp`). The agent denies what waits and stops the coding agent.

## Not covered

Rooms, message signing and metrics options (see the upstream page above), the rights service, running the agent in a microVM, and the
XMPP server itself.
