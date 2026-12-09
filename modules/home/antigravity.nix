# modules/home/antigravity.nix
# Install the Antigravity CLI (`agy`) only, never the IDE or its app bundle. opt-in: home.antigravity.enable.
# The default package is `antigravity-cli` (from the agent-env overlay): one binary, bin/agy. nixpkgs's
# `antigravity` is the IDE, a different package that ships Antigravity.app on macOS; the assertion below
# refuses it, so a mistaken `package` override cannot put an app in the profile.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.home.antigravity;
in
{
  options.home.antigravity = {
    enable = lib.mkEnableOption "the Antigravity CLI (agy only, no IDE or GUI app)";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.antigravity-cli;
      defaultText = lib.literalExpression "pkgs.antigravity-cli";
      description = "The Antigravity CLI package. It must provide only `bin/agy`.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = (cfg.package.meta.mainProgram or "") == "agy";
        message = "home.antigravity.package must be the agy CLI (mainProgram agy), not the Antigravity IDE.";
      }
    ];
    home.packages = [ cfg.package ];
  };
}
