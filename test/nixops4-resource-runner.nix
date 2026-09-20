# Run:
#   nix build .#checks.<system>.nixops4-resource-runner
#
# This covers the nixops4-resource-runner CLI itself, so far on `create` and
# `destroy`. Each case runs one subcommand against the fixture provider and
# checks both halves of the round trip, the response the runner prints and the
# effect the provider had on disk. The fixture provider stands in because its
# resources need no more than a file in the build directory.
#
# Provider behaviour is covered elsewhere: test/nixops4-resources-local.nix
# for the local provider's resources, and the integration tests for nixops4's
# own use of the protocol.
{
  jq,
  nixops4-resource-runner,
  nixops4-resources-fixture,
  runCommand,
}:

runCommand "check-nixops4-resource-runner"
  {
    nativeBuildInputs = [
      nixops4-resource-runner
      nixops4-resources-fixture
      jq
    ];
  }
  ''
    nixops4-resource-runner create \
      --provider-exe nixops4-resources-fixture \
      --type stateful_state_file \
      --stateful \
      --input-str name state.json \
      > create.json
    cat create.json

    # stateful_state_file declares no outputs, so the response carries none.
    jq -e '. == {}' create.json

    [[ -f state.json ]]
    # create materialises the empty-state skeleton so a later state_read has
    # something to read even before the first event.
    jq -e '. == {"_type": "nixopsState", "resources": {}, "deployments": {}}' state.json

    nixops4-resource-runner destroy \
      --provider-exe nixops4-resources-fixture \
      --type stateful_state_file \
      --inputs-json '{"name": "state.json"}' \
      --outputs-json '{}'

    [[ ! -e state.json ]]

    touch $out
  ''
