# modules/profile-lib.nix
# Pure Nix validator and JSON catalog emitter for declarative agent profiles consumed by
# sandy-host-executor / sandy-cli (or any scheduler) and NixOS sandbox modules.
# Zero microvm or hypervisor options live here: callers pass topology bindings when publishing.
{
  lib,
  profiles,
}:
let
  validHarnesses = [
    "claude"
    "antigravity"
    "omp"
    "codex"
    "opencode"
  ];
  validAuthKinds = [
    "secret-env"
    "ro-input-dir"
    "proxy"
    "none"
  ];
  isHostPort =
    s:
    let
      m = builtins.match "([A-Za-z0-9.-]+):([1-9][0-9]{0,4})" s;
    in
    m != null && (lib.toInt (builtins.elemAt m 1)) <= 65535;

  validateProfile =
    name: p:
    let
      rt = p.runtime or { };
      h = p.harness or { };
      m = p.models or { };
      auth = rt.auth or { };
      mem = rt.mem or 0;
      vcpu = rt.vcpu or 0;
      egress = rt.egress or [ ];
      memory = rt.memory or { enable = false; };
      badEgress = builtins.filter (e: !(isHostPort e)) egress;
    in
    assert lib.assertMsg (
      builtins.isString (p.description or null) && lib.trim p.description != ""
    ) "profile '${name}': description must be a non-empty string";
    assert lib.assertMsg (builtins.elem (h.kind or "") validHarnesses)
      "profile '${name}': harness.kind '${toString (h.kind or "")}' must be one of ${toString validHarnesses}";
    assert lib.assertMsg (
      builtins.isList (h.command or null) && h.command != [ ] && builtins.all builtins.isString h.command
    ) "profile '${name}': harness.command must be a non-empty list of strings";
    assert lib.assertMsg (builtins.isBool (
      h.acp or null
    )) "profile '${name}': harness.acp must be a boolean";
    assert lib.assertMsg (
      builtins.isString (m.default or null) && m.default != ""
    ) "profile '${name}': models.default must be a non-empty string";
    assert lib.assertMsg (
      builtins.isList (m.supported or null) && builtins.elem m.default m.supported
    ) "profile '${name}': models.supported must include models.default ('${m.default}')";
    assert lib.assertMsg (
      builtins.isInt mem && mem >= 512
    ) "profile '${name}': runtime.mem must be an integer >= 512 MiB";
    # QEMU hangs when guest memory is literally 2048 MiB (microvm-nix/microvm.nix#171).
    assert lib.assertMsg (mem != 2048)
      "profile '${name}': runtime.mem must not be exact 2048 MiB (hits QEMU 2GB hang microvm.nix#171; use 2560+)";
    assert lib.assertMsg (
      builtins.isInt vcpu && vcpu >= 1
    ) "profile '${name}': runtime.vcpu must be an integer >= 1";
    assert lib.assertMsg (
      badEgress == [ ]
    ) "profile '${name}': invalid runtime.egress host:port entries: ${toString badEgress}";
    assert lib.assertMsg (builtins.elem (auth.kind or "") validAuthKinds)
      "profile '${name}': runtime.auth.kind '${toString (auth.kind or "")}' must be one of ${toString validAuthKinds}";
    {
      inherit name;
      description = p.description;
      harness = {
        inherit (h) kind command acp;
      };
      models = {
        inherit (m) default supported;
        tiers = m.tiers or { };
      };
      capabilities = p.capabilities or [ ];
      runtime = {
        inherit
          mem
          vcpu
          egress
          ;
        auth = {
          kind = auth.kind;
          name = auth.name or "";
        };
        memory =
          if memory.enable or false then
            {
              enable = true;
              vsockPort = memory.vsockPort or 5005;
              gatewayUrl = memory.gatewayUrl or "http://127.0.0.1:${toString (memory.vsockPort or 5005)}";
              mcpPath = memory.mcpPath or "/mcp";
              traceBank = memory.traceBank or "work/traces";
              curatedBank = memory.curatedBank or "org/curated";
            }
          else
            { enable = false; };
      };
      topologies = p.topologies or { };
    };

  validated = lib.mapAttrs validateProfile profiles;

  catalog = {
    schemaVersion = 1;
    profiles = validated;
  };

  # Convert one validated profile into a NixOS module for `nixosModules.sandbox`.
  toSandboxModule =
    name:
    {
      bundle ? null,
      targetHomes ? null,
      memoryPackage ? null,
      extraInjectFiles ? [ ],
      extraStageInputs ? [ ],
    }:
    let
      raw = profiles.${name};
      p = validated.${name};
      memCfg = p.runtime.memory;
    in
    {
      sandbox = {
        tools = [ p.harness.kind ];
        acp = p.harness.acp;
        compression = false;
        injectFiles = (raw.injectFiles or [ ]) ++ extraInjectFiles;
        stageInputs = (raw.stageInputs or [ ]) ++ extraStageInputs;
      }
      // lib.optionalAttrs (bundle != null) { inherit bundle; }
      // lib.optionalAttrs (targetHomes != null) { inherit targetHomes; }
      // lib.optionalAttrs memCfg.enable {
        memory = {
          enable = true;
          gatewayUrl = memCfg.gatewayUrl;
          mcpPath = memCfg.mcpPath;
          traceBank = memCfg.traceBank;
          curatedBank = memCfg.curatedBank;
          tokenEnvVar = null;
        }
        // lib.optionalAttrs (memoryPackage != null) { package = memoryPackage; };
      };
    };
in
{
  inherit
    catalog
    validated
    toSandboxModule
    ;
  catalogJson = builtins.toJSON catalog;
}
