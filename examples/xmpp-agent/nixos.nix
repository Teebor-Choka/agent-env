# NixOS side of the xmpp-agent example: the agent environment's sandbox account plus the xmpp-agent service that runs as it.
# Every value is a placeholder. The domain is chat.example.org; replace each one before you deploy.
{ ... }:
{
  # The account the coding agent runs as, with its harness config in the home (agent-env's sandbox module).
  sandbox.tools = [ "claude" ];

  services.xmpp-agent = {
    enable = true;

    # The agent's XMPP account. Create it with `xmpp-agent-provision add-bot --user agent` (see docs/xmpp-agent-setup.md).
    jid = "bot-agent@chat.example.org";

    # A file you create by hand. Never a value in this configuration and never a path in the Nix store: the module refuses both.
    # systemd loads it as a credential, so the file may be owned by root with mode 0400.
    passwordFile = "/run/secrets/xmpp-agent-password";

    # Who may talk to the agent, and who may approve its tool use.
    allowed = [ "alice@chat.example.org" ];
    approvers = [ "alice@chat.example.org" ];

    # The coding agent. Not bundled: install a `claude-agent-acp` and point at it. The default (null) looks it up on the PATH.
    # agentCommand = "/run/current-system/sw/bin/claude-agent-acp";

    # Run as the sandbox account, so the agent finds the model login in that account's home (log in once as that user).
    user = "user";
    cwd = "/home/user/work";
    logPath = "/home/user/xmpp-agent.log";
  };
}
