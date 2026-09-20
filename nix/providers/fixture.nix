thisFlake@{ withSystem }:

# Test-only provider module exposing `nixops4-resources-fixture`.
{
  lib,
  resourceProviderSystem,
  ...
}:
let
  inherit (lib) mkOption types;
in
{
  name = "Fixture Provider";
  description = ''
    Test-only provider exercising the NixOps4 resource-protocol
    surface. Not for real deployments.
  '';
  sourceBaseUrl = "https://github.com/nixops4/nixops4/tree/main";
  sourceName = "nixops4";
  executable = thisFlake.withSystem resourceProviderSystem (
    { config, ... }:
    "${config.packages.nixops4-resources-fixture-release}/bin/nixops4-resources-fixture"
  );
  resourceTypes = {
    stateful_state_file = {
      description = ''
        A state resource whose own state has to be tracked in turn,
        by the state resource it references through the usual `state`
        option.

        This implementation is simpler than `local`'s `state_file`,
        because testing nixops4's state coordinating logic does not
        require a full fledged implementation.

        State is kept as a single JSON document, patched in place on
        each state event, rather than as the event log that
        `nixops4-resources-local`'s `state_file` writes.
      '';
      requireState = true;
      providesState = true;
      inputs = {
        options = {
          name = mkOption {
            type = types.str;
            description = ''
              Path of the JSON document containing the stored state.
            '';
          };
          refuse_state_event = mkOption {
            type = types.bool;
            default = false;
            description = ''
              Whether to fail every state event, so that a deployment can
              exercise what NixOps4 reports when a state update is lost.
            '';
          };
        };
      };
      outputs = {
        options = { };
      };
    };
    undestroyable = {
      description = ''
        Creates and updates without doing anything; always fails to
        destroy. Lets a test watch a destroy fail and then see the
        resource still in state.
      '';
      requireState = true;
      inputs = {
        options = {
          reason = mkOption {
            type = types.str;
            default = "undestroyable by construction";
            description = ''
              Text the provider puts in the error it fails with.
            '';
          };
        };
      };
      outputs = {
        options = { };
      };
    };
  };
}
