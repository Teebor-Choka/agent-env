# nix-darwin side of the xmpp-agent example: a launchd user agent that runs as the logged-in user.
# Every value is a placeholder; replace each one before you deploy.
{ ... }:
{
  # nix-darwin runs activation as root and applies a per-user launchd agent to `system.primaryUser`: name the user whose Mac this is.
  system.primaryUser = "user";
  system.stateVersion = 7; # set once on a new install, then leave it

  services.xmpp-agent = {
    enable = true;

    # The agent's XMPP account. Create it with `xmpp-agent-provision add-bot --user agent` (see docs/xmpp-agent-setup.md).
    jid = "bot-agent@chat.example.org";

    # A file you create by hand, readable by you only (mode 0400). Never a value here and never a path in the Nix store.
    passwordFile = "/Users/user/.config/xmpp-agent/password";

    # Who may talk to the agent, and who may approve its tool use.
    allowed = [ "alice@chat.example.org" ];
    approvers = [ "alice@chat.example.org" ];

    # The coding agent. Not bundled: install a `claude-agent-acp` and point at it. The default (null) looks it up on the PATH.
    # The agent needs its own model login: log in once as this user on this Mac.
    # agentCommand = "/Users/user/.local/bin/claude-agent-acp";

    cwd = "/Users/user/work";
    logPath = "/Users/user/Library/Logs/xmpp-agent.log";
    outputPath = "/Users/user/Library/Logs/xmpp-agent.out";
  };
}
