# checks/meta.nix
# Guards the checks themselves: a suite file under tests/ that no check references never runs, and
# CI stays green while the behaviour it covers goes untested.
{ lib, pkgs }:
let
  checksDir = builtins.readDir ../checks;
  wired = lib.concatStringsSep "\n" (
    [ (builtins.readFile ../flake.nix) ]
    ++ lib.mapAttrsToList (n: _: builtins.readFile (../checks + "/${n}")) (
      lib.filterAttrs (n: t: t == "regular" && lib.hasSuffix ".nix" n) checksDir
    )
  );
  isSuite = n: lib.hasInfix "-suite." n || lib.hasSuffix ".mjs" n;
  orphans = lib.filter (n: isSuite n && !(lib.hasInfix n wired)) (
    lib.attrNames (lib.filterAttrs (_: t: t == "regular") (builtins.readDir ../tests))
  );
in
{
  suites-wired = pkgs.runCommand "suites-wired" { } ''
    ${lib.optionalString (orphans != [ ]) ''
      printf 'tests/%s is not referenced by flake.nix or checks/*.nix\n' ${lib.escapeShellArgs orphans} >&2
      exit 1
    ''}
    touch "$out"
  '';
}
