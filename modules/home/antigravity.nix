# modules/home/antigravity.nix
# Install the Antigravity CLI only, not the GUI app. opt-in: home.antigravity.enable.
# The package ships Antigravity.app (macOS) plus bin/antigravity. Linking just bin/ keeps the .app out of
# the profile, so no app bundle lands in ~/Applications. On macOS the launcher resolves its symlink back
# to the .app in the store, so the CLI still runs.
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
    enable = lib.mkEnableOption "the Antigravity CLI (bin/antigravity only, no GUI app)";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.antigravity;
      defaultText = lib.literalExpression "pkgs.antigravity";
      description = "The full Antigravity package. Only its `bin/antigravity` is installed.";
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [
      (pkgs.runCommand "antigravity-cli" { } ''
        mkdir -p $out/bin
        ln -s ${cfg.package}/bin/antigravity $out/bin/antigravity
      '')
    ];
  };
}
