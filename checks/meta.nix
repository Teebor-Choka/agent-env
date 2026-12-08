# checks/meta.nix
# Guards the checks themselves: a test script under tests/ that no check references never runs, and
# CI stays green while the behaviour it covers goes untested.
{ lib, pkgs }:
let
  # Every .sh / .mjs / .bats file below tests/ (fixtures excluded), as a path relative to tests/.
  listFiles =
    rel:
    lib.concatLists (
      lib.mapAttrsToList (
        n: t:
        let
          r = if rel == "" then n else "${rel}/${n}";
        in
        if t == "directory" then lib.optionals (r != "fixtures") (listFiles r) else [ r ]
      ) (builtins.readDir (if rel == "" then ../tests else ../tests + "/${rel}"))
    );
  isTest =
    f:
    lib.any (e: lib.hasSuffix e f) [
      ".sh"
      ".mjs"
      ".bats"
    ];

  # Text a reference may live in: Nix sources with `#` comments cut, so a mention in a comment
  # does not count as wiring.
  stripComments =
    text:
    lib.concatMapStringsSep "\n" (l: builtins.head (lib.splitString "#" l)) (lib.splitString "\n" text);
  # A path reference `tests/<rel>` that ends at a non-name character, so `merge-suite.sh` is not
  # found inside `settings-merge-suite.sh`.
  mentions =
    text: rel:
    lib.any builtins.isList (builtins.split "tests/${lib.escapeRegex rel}[^A-Za-z0-9_.-]" text);
  ancestors =
    rel:
    let
      parts = lib.init (lib.splitString "/" rel);
    in
    lib.genList (i: lib.concatStringsSep "/" (lib.take (i + 1) parts)) (builtins.length parts);
  # A file is wired when its own path, or a directory above it, is referenced.
  findOrphans =
    { files, sources }:
    let
      text = (stripComments (lib.concatStringsSep "\n" sources)) + "\n";
    in
    lib.filter (f: !(lib.any (mentions text) ([ f ] ++ ancestors f))) files;

  # Cases for findOrphans itself, so the guard cannot rot into a check that always passes.
  logicCases = [
    {
      name = "reference by path";
      files = [ "a-suite.sh" ];
      sources = [ "bash ${"$"}{../tests/a-suite.sh}" ];
      expect = [ ];
    }
    {
      name = "unreferenced file";
      files = [ "a-suite.sh" ];
      sources = [ "" ];
      expect = [ "a-suite.sh" ];
    }
    {
      name = "name found only inside a longer name";
      files = [ "merge-suite.sh" ];
      sources = [ "../tests/settings-merge-suite.sh" ];
      expect = [ "merge-suite.sh" ];
    }
    {
      name = "name found only in a comment";
      files = [ "a-suite.sh" ];
      sources = [ "# see ../tests/a-suite.sh\nx = 1;" ];
      expect = [ "a-suite.sh" ];
    }
    {
      name = "reference at end of text";
      files = [ "a-suite.sh" ];
      sources = [ "../tests/a-suite.sh" ];
      expect = [ ];
    }
    {
      name = "script not named suite";
      files = [ "t3-run-vm.sh" ];
      sources = [ "" ];
      expect = [ "t3-run-vm.sh" ];
    }
    {
      name = "nested file covered by its directory";
      files = [ "e2e/render.bats" ];
      sources = [ "src = ../tests/e2e;" ];
      expect = [ ];
    }
    {
      name = "nested file whose directory is not referenced";
      files = [ "e2e/render.bats" ];
      sources = [ "src = ../tests/e2e-other;" ];
      expect = [ "e2e/render.bats" ];
    }
  ];
  logicFailures = lib.concatMap (
    c:
    let
      got = findOrphans { inherit (c) files sources; };
    in
    lib.optional (got != c.expect) "${c.name}: got [${toString got}], want [${toString c.expect}]"
  ) logicCases;

  checksDir = builtins.readDir ../checks;
  sources = [
    (builtins.readFile ../flake.nix)
  ]
  ++ lib.mapAttrsToList (n: _: builtins.readFile (../checks + "/${n}")) (
    lib.filterAttrs (n: t: t == "regular" && lib.hasSuffix ".nix" n) checksDir
  );
  orphans = findOrphans {
    files = lib.filter isTest (listFiles "");
    inherit sources;
  };
  failures =
    logicFailures ++ map (f: "tests/${f} is not referenced by flake.nix or checks/*.nix") orphans;
in
{
  suites-wired = pkgs.runCommand "suites-wired" { } ''
    ${lib.optionalString (failures != [ ]) ''
      printf '%s\n' ${lib.escapeShellArgs failures} >&2
      exit 1
    ''}
    touch "$out"
  '';
}
