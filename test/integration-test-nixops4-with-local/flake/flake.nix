# Part of test: ../check.nix
# It can only be used as part of that.
{
  inputs = {
    nixpkgs.url = "@nixpkgs@";
    nixops4.url = "@nixops4@";
    flake-parts.url = "@flake-parts@";
    flake-parts.inputs.nixpkgs-lib.follows = "nixpkgs";
  };

  outputs =
    inputs@{ flake-parts, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } (
      { ... }:
      {
        imports = [
          inputs.nixops4.modules.flake.default
        ];
        systems = [ "@system@" ];
        nixops4 =
          {
            lib,
            providers,
            withResourceProviderSystem,
            members,
            ...
          }:
          {
            # Provider is defined at root level and inherited by all nested composites
            providers.local = inputs.nixops4.modules.nixops4Provider.local;
            providers.fixture = inputs.nixops4.modules.nixops4Provider.fixture;

            members.myDeployment = {
              members.hello = {
                type = providers.local.exec;
                inputs = {
                  # TODO: test framework to run pre-evaluate something like this
                  # executable = withResourceProviderSystem ({ pkgs, lib, ... }:
                  #   lib.getExe pkgs.hello
                  # );
                  #
                  # Use PATH for now
                  executable = "hello";
                  args = [
                    "--greeting"
                    "Hallo wereld"
                  ];
                };
              };
              members."file.txt" = {
                type = providers.local.file;
                inputs = {
                  name = "file.txt";
                  contents = members.myDeployment.members.hello.outputs.stdout;
                };
              };
            };

            members.failingDeployment = {
              members.hello = {
                type = providers.local.exec;
                inputs = {
                  executable = "die";
                  args = [ "oh no, this and that failed" ];
                };
              };
              members."file.txt" = {
                type = providers.local.file;
                inputs = {
                  name = "file.txt";
                  contents = members.failingDeployment.members.hello.outputs.stdout;
                };
              };
            };

            members.statefulDeployment =
              {
                lib,
                config,
                members,
                ...
              }:
              {
                options = {
                  currentVersion = lib.mkOption {
                    description = ''
                      This represents the development of this deployment.
                      We could have had source code, references to packages, etc, but we're actually deploying just a version number for simplicity.
                    '';
                  };
                };
                config = {
                  currentVersion = 1;

                  members.state = {
                    type = providers.local.state_file;
                    inputs.name = "nixops4-state.json";
                  };

                  members.initial_version = {
                    type = providers.local.memo;
                    state = members.state;
                    inputs.initialize_with = config.currentVersion;
                  };

                  members.initial_version_file = {
                    type = providers.local.file;
                    inputs.name = "initial-version.md";
                    inputs.contents = ''
                      # This is a fake deployment, which is aware of which version was initially deployed, much like NixOS stateVersion
                      My initial version: ${toString members.initial_version.outputs.value}
                    '';
                  };

                  members.current_version_file = {
                    type = providers.local.file;
                    inputs.name = "current-version.md";
                    inputs.contents = ''
                      We're now at version ${toString config.currentVersion}.
                    '';
                  };
                };
              };

            # For `state dump` read-only tests: the state provider's
            # `name` input depends on another (uncreated) resource's output,
            # so read-only dependency resolution has nothing in state to fall
            # back to and must fail with a suitable error.
            members.stateDumpDepStateless =
              { members, ... }:
              {
                members.upstream = {
                  type = providers.local.exec;
                  inputs.executable = "hello";
                  inputs.args = [
                    "--greeting"
                    "state-name-from-stateless"
                  ];
                };
                members.state = {
                  type = providers.local.state_file;
                  inputs.name = members.upstream.outputs.stdout;
                };
              };

            # A state file that is itself tracked, by another state file.
            # Its own state is recorded there, so NixOps can tell a state that
            # is gone from one that was never created, and the provider can
            # move the file when the name changes.
            members.trackedStateFile =
              { members, ... }:
              {
                members.outerState = {
                  type = providers.local.state_file;
                  inputs.name = "tracked-outer-state.json";
                };
                members.innerState = {
                  type = providers.local.state_file;
                  state = members.outerState;
                  inputs.name = import ./tracked-inner-name.nix;
                };
                members.thing = {
                  type = providers.local.memo;
                  state = members.innerState;
                  inputs.initialize_with = "tracked";
                };
              };

            # As above, except a file already exists at the inner state
            # file's path, so its create refuses.
            members.trackedStateFileTaken =
              { members, ... }:
              {
                members.outerState = {
                  type = providers.local.state_file;
                  inputs.name = "taken-outer-state.json";
                };
                members.innerState = {
                  type = providers.local.state_file;
                  state = members.outerState;
                  inputs.name = "tracked-taken-state.json";
                };
                members.thing = {
                  type = providers.local.memo;
                  state = members.innerState;
                  inputs.initialize_with = "taken";
                };
              };

            # As above, but the state provider depends on a stateful resource.
            members.stateDumpDepStateful =
              { members, ... }:
              {
                members.upstreamState = {
                  type = providers.local.state_file;
                  inputs.name = "upstream-state.json";
                };
                members.upstream = {
                  type = providers.local.memo;
                  state = members.upstreamState;
                  inputs.initialize_with = "state-name-from-stateful.json";
                };
                members.state = {
                  type = providers.local.state_file;
                  inputs.name = members.upstream.outputs.value;
                };
                # Tracked in `state`, so that a dump of `state` contains it,
                # which tells it apart from the other state file here and
                # from a state file that is not there at all.
                members.leaf = {
                  type = providers.local.memo;
                  state = members.state;
                  inputs.initialize_with = "leaf-of-stateful";
                };
              };

            # This is a comprehensive nested deployment test
            # It demonstrates resources with cross-deployment dependencies
            # and complex state management across multiple deployment levels
            members.nestedDeployment =
              { members, ... }:
              {
                # Parent deployment creates a state file and some config values
                members.parentState = {
                  type = providers.local.state_file;
                  inputs.name = "nested-parent-state.json";
                };

                members.parentVersion = {
                  type = providers.local.memo;
                  state = members.parentState;
                  inputs.initialize_with = "v1.0.0";
                };

                members.parentConfig = {
                  type = providers.local.memo;
                  state = members.parentState;
                  inputs.initialize_with = "production";
                };

                # Child composite 1 - frontend
                # Uses outer `members` from closure to reference parent-level siblings
                members.frontend = {
                  # A nested memo with static input for testing state persistence directly
                  members.staticVersion = {
                    type = providers.local.memo;
                    state = members.parentState;
                    inputs.initialize_with = "nested-static-v1";
                  };

                  members.webVersion = {
                    type = providers.local.memo;
                    state = members.parentState;
                    inputs.initialize_with = "frontend-${members.parentVersion.outputs.value}";
                  };

                  members.webConfig = {
                    type = providers.local.memo;
                    state = members.parentState;
                    inputs.initialize_with = "web-${members.parentConfig.outputs.value}";
                  };

                  # Nested composite within frontend
                  members.assets = {
                    members.assetVersion = {
                      type = providers.local.memo;
                      state = members.parentState;
                      inputs.initialize_with = "assets-${members.frontend.members.webVersion.outputs.value}";
                    };

                    members.assetConfig = {
                      type = providers.local.memo;
                      state = members.parentState;
                      inputs.initialize_with = "cdn-config-${members.frontend.members.webConfig.outputs.value}";
                    };
                  };
                };

                # Child composite 2 - backend
                members.backend = {
                  members.apiVersion = {
                    type = providers.local.memo;
                    state = members.parentState;
                    inputs.initialize_with = "api-${members.parentVersion.outputs.value}";
                  };

                  members.apiConfig = {
                    type = providers.local.memo;
                    state = members.parentState;
                    inputs.initialize_with = "backend-${members.parentConfig.outputs.value}-frontend-${members.frontend.members.webVersion.outputs.value}";
                  };

                  # Database composite nested in backend
                  members.database = {
                    members.dbVersion = {
                      type = providers.local.memo;
                      state = members.parentState;
                      inputs.initialize_with = "db-${members.backend.members.apiVersion.outputs.value}";
                    };

                    members.dbConfig = {
                      type = providers.local.memo;
                      state = members.parentState;
                      inputs.initialize_with = "postgres-${members.backend.members.apiConfig.outputs.value}";
                    };
                  };
                };

                # Parent resource that depends on child members
                members.deploymentSummary = {
                  type = providers.local.memo;
                  state = members.parentState;
                  inputs.initialize_with = lib.concatStringsSep "|" [
                    "parent:${members.parentVersion.outputs.value}"
                    "static:${members.frontend.members.staticVersion.outputs.value}"
                    "frontend:${members.frontend.members.webVersion.outputs.value}"
                    "backend:${members.backend.members.apiVersion.outputs.value}"
                    "assets:${members.frontend.members.assets.members.assetVersion.outputs.value}"
                    "db:${members.backend.members.database.members.dbVersion.outputs.value}"
                  ];
                };
              };

            # Test case: structural dependency on nested composite's members.
            # The SET of members inside a composite depends on a sibling resource output.
            # ListMembers for the nested composite will detect a structural dependency
            # because it needs the resource output to determine which members exist.
            members.structuralDeploymentsAttr =
              { members, ... }:
              {
                members.stateFile = {
                  type = providers.local.state_file;
                  inputs.name = "structural-deployments-state.json";
                };

                # This resource's output determines which members exist in the nested composite
                members.selector = {
                  type = providers.local.memo;
                  state = members.stateFile;
                  inputs.initialize_with = "enabled";
                };

                # The composite always exists, but its members are conditional.
                # When enumerating conditionalChild's members, the evaluator detects
                # a structural dependency on selector.outputs.value.
                members.conditionalChild = {
                  members = lib.optionalAttrs (members.selector.outputs.value == "enabled") {
                    childResource = {
                      type = providers.local.memo;
                      state = members.stateFile;
                      inputs.initialize_with = "child-value";
                    };
                  };
                };
              };

            # Test case: structural dependency on resources within a nested composite.
            # The SET of resources in a nested composite depends on a parent resource output.
            # ListMembers for the nested composite will detect a structural dependency.
            members.structuralResourcesAttr =
              { members, ... }:
              {
                members.stateFile = {
                  type = providers.local.state_file;
                  inputs.name = "structural-resources-state.json";
                };

                # This resource's output determines which resources exist in the child
                members.selector = {
                  type = providers.local.memo;
                  state = members.stateFile;
                  inputs.initialize_with = "enabled";
                };

                # The composite always exists, but its members are conditional.
                # This is the same pattern as structuralDeploymentsAttr but tests
                # that it works at any nesting level.
                members.child = {
                  members = lib.optionalAttrs (members.selector.outputs.value == "enabled") {
                    conditionalResource = {
                      type = providers.local.memo;
                      state = members.stateFile;
                      inputs.initialize_with = "conditional-value";
                    };
                  };
                };
              };

            # Test case: dynamic member kind based on resource output.
            # The member's KIND (resource vs composite) depends on a resource output.
            # LoadMember needs to resolve this dependency to determine the kind.
            # Test: DYNAMIC MEMBER KIND in check.nix
            members.dynamicKind =
              { members, ... }:
              {
                members.stateFile = {
                  type = providers.local.state_file;
                  inputs.name = "dynamic-kind-state.json";
                };

                # This resource's output determines whether dynamicMember is a resource or composite
                members.selector = {
                  type = providers.local.memo;
                  state = members.stateFile;
                  inputs.initialize_with = "resource"; # could be "composite" to test the other branch
                };

                # This member's kind depends on selector.outputs.value
                members.dynamicMember =
                  if members.selector.outputs.value == "resource" then
                    {
                      type = providers.local.memo;
                      state = members.stateFile;
                      inputs.initialize_with = "I am a resource";
                    }
                  else
                    {
                      members.nestedResource = {
                        type = providers.local.memo;
                        state = members.stateFile;
                        inputs.initialize_with = "I am inside a composite";
                      };
                    };
              };

            # Test case: nested composite with unreferenced resources.
            # The nested composite has resources that are NOT referenced by
            # any parent resource input. ListMembers discovers them.
            # Test: UNREFERENCED NESTED COMPOSITE in check.nix
            members.unreferencedNesting =
              { members, ... }:
              {
                # Parent state file
                members.stateFile = {
                  type = providers.local.state_file;
                  inputs.name = "unreferenced-nesting-state.json";
                };

                # A simple parent resource - does NOT reference nested composite
                members.parentResource = {
                  type = providers.local.memo;
                  state = members.stateFile;
                  inputs.initialize_with = "parent-value";
                };

                # Nested composite with resources that should be applied
                # but are never referenced by the parent
                members.orphan = {
                  members.orphanedResource = {
                    type = providers.local.memo;
                    state = members.stateFile;
                    inputs.initialize_with = "orphan-value";
                  };
                };
              };

            # Test cases: an evaluation error in various places, to cover error reporting.
            members.evalErrorInMember = {
              members.bad = throw "boom-member";
            };

            members.evalErrorInType = {
              members.bad = {
                type = throw "boom-type";
                inputs = { };
              };
            };

            members.evalErrorInState = {
              members.bad = {
                type = providers.local.exec;
                state = throw "boom-state";
                inputs.executable = "true";
                inputs.args = [ ];
              };
            };

            members.evalErrorListMembers = {
              members = throw "boom-list-members";
            };

            members.evalErrorInInputs = {
              members.bad = {
                type = providers.local.exec;
                inputs = throw "boom-inputs";
              };
            };

            members.evalErrorInInputValue = {
              members.bad = {
                type = providers.local.exec;
                inputs.executable = throw "boom-input-value";
                inputs.args = [ ];
              };
            };

            # Test case: state reference points to a composite instead of a resource.
            # This should trigger: "Expected resource at {path}, but found composite"
            members.statePointsToComposite = {
              # A nested composite (not a resource)
              members.nestedComposite = {
                members.innerResource = {
                  type = providers.local.exec;
                  inputs.executable = "true";
                  inputs.args = [ ];
                };
              };

              # This resource's state incorrectly points to the composite
              members.badResource = {
                type = providers.local.memo;
                state = [
                  "statePointsToComposite"
                  "nestedComposite"
                ]; # ERROR: points to composite, not resource!
                inputs.initialize_with = "will-fail";
              };
            };

            # Test case: state reference points to a non-existent member.
            # This should trigger an error during member loading.
            members.statePointsToNonexistent = {
              # This resource's state points to a member that doesn't exist
              members.badResource = {
                type = providers.local.memo;
                state = [
                  "statePointsToNonexistent"
                  "nonExistentMember"
                ]; # ERROR: no such member!
                inputs.initialize_with = "will-fail";
              };
            };

            # Test case: state reference points to a resource in a non-existent composite.
            # This should trigger: "Expected composite at {path}, but found resource"
            # or a member loading error.
            members.stateInNonexistentComposite = {
              # A simple resource (not a composite)
              members.simpleResource = {
                type = providers.local.exec;
                inputs.executable = "true";
                inputs.args = [ ];
              };

              # This resource's state tries to access a child of a resource
              # (treating the resource as if it were a composite)
              members.badResource = {
                type = providers.local.memo;
                state = [
                  "stateInNonexistentComposite"
                  "simpleResource"
                  "child"
                ]; # ERROR: simpleResource is not a composite!
                inputs.initialize_with = "will-fail";
              };
            };

            # Test case: state reference names a resource whose type does not
            # store state.
            members.stateIsNotAStateResource = {
              members.plainFile = {
                type = providers.local.file;
                inputs.name = "not-a-state-store.txt";
                inputs.contents = "plain";
              };

              members.badResource = {
                type = providers.local.memo;
                state = [
                  "stateIsNotAStateResource"
                  "plainFile"
                ]; # ERROR: a file does not store state!
                inputs.initialize_with = "will-fail";
              };
            };

            # Test case: editing the declaration of an untracked resource
            # The previous name went unrecorded, so the apply cannot
            # carry it over and leaves the old file behind.
            members.renameDeployment =
              { members, ... }:
              {
                members.untracked = {
                  type = providers.local.file;
                  inputs.name = import ./rename-stateless-name.nix;
                  inputs.contents = "untracked";
                };
              };

            # Test case: a state file that the test makes unwritable
            members.unrecordableDeployment =
              { members, ... }:
              {
                members.state = {
                  type = providers.local.state_file;
                  inputs.name = "unrecordable-state.json";
                };

                members.thing = {
                  type = providers.local.file;
                  state = members.state;
                  inputs.name = "unrecordable-thing.txt";
                  inputs.contents = "unrecordable";
                };
              };

            # Test case: `state dump` of a state resource that nothing has
            # created. Its state file is used by no other case, so the dump
            # finds it missing however the suite is ordered.
            members.stateDumpMissing =
              { members, ... }:
              {
                members.state = {
                  type = providers.local.state_file;
                  inputs.name = "state-dump-missing.json";
                };
              };

            # Applied by the test, so that the state file below exists and can
            # be read. It contains the state of this deployment's own resources.
            members.unappliedStateSetup =
              { members, ... }:
              {
                members.state = {
                  type = providers.local.state_file;
                  inputs.name = "unapplied-state-outer.json";
                };

                members.marker = {
                  type = providers.local.memo;
                  state = members.state;
                  inputs.initialize_with = "marker";
                };
              };

            # Test case: a tracked state resource that is never applied, so
            # the state resource tracking it contains no state for it. Never
            # applied by the test; `outerState` names the file that
            # unappliedStateSetup wrote.
            members.unappliedStateDeployment =
              { members, ... }:
              {
                members.outerState = {
                  type = providers.local.state_file;
                  inputs.name = "unapplied-state-outer.json";
                };

                members.innerState = {
                  type = providers.fixture.stateful_state_file;
                  state = members.outerState;
                  inputs.name = "unapplied-state-inner.json";
                };
              };

            # Test case: editing the declaration of a tracked resource.
            # The state records the previous name, so the provider can rename
            # the file it already made.
            members.renameTrackedDeployment =
              { members, ... }:
              {
                members.state = {
                  type = providers.local.state_file;
                  inputs.name = "rename-tracked-state.json";
                };

                members.tracked = {
                  type = providers.local.file;
                  state = members.state;
                  inputs.name = import ./rename-tracked-name.nix;
                  inputs.contents = import ./rename-tracked-contents.nix;
                };
              };

            # Test case: the destroy command
            members.destroyDeployment =
              { members, ... }:
              {
                members.state = {
                  type = providers.local.state_file;
                  inputs.name = "destroy-state.json";
                };

                members.doomed = {
                  type = providers.fixture.stateful_state_file;
                  state = members.state;
                  inputs.name = "destroy-doomed.json";
                };

                members.scratch = {
                  type = providers.local.file;
                  inputs.name = "destroy-scratch.txt";
                  inputs.contents = "scratch";
                };

                members.throwingInput = {
                  type = providers.local.file;
                  state = members.state;
                  inputs.name = "destroy-throwing-input.txt";
                  inputs.contents = import ./destroy-throwing-input.nix;
                };

                # A pair for the question of what a destroy evaluates. The
                # record contains `dependent`'s inputs, so the test can destroy
                # `source` first and still destroy `dependent` afterwards.
                members.source = {
                  type = providers.local.memo;
                  state = members.state;
                  inputs.initialize_with = "from-the-source";
                };

                members.dependent = {
                  type = providers.local.file;
                  state = members.state;
                  inputs.name = "destroy-dependent.txt";
                  inputs.contents = members.source.outputs.value;
                };

                # An untracked resource whose input comes from another
                # untracked one, so that the test can show the destroy
                # refusing what it cannot evaluate.
                members.statelessSource = {
                  type = providers.local.exec;
                  inputs.executable = "echo";
                  inputs.args = [
                    "-n"
                    "from-the-stateless-source"
                  ];
                };

                members.statelessDependent = {
                  type = providers.local.file;
                  inputs.name = "destroy-stateless-dependent.txt";
                  inputs.contents = members.statelessSource.outputs.stdout;
                };

                # Untracked, with its input from a tracked resource, so that
                # the test can destroy it while that input comes from the
                # record.
                members.dependentOnRecorded = {
                  type = providers.local.file;
                  inputs.name = "destroy-dependent-on-recorded.txt";
                  inputs.contents = members.source.outputs.value;
                };

                # Always fails to destroy, so the test can observe that
                # and see the resource still in state.
                members.stubborn = {
                  type = providers.fixture.undestroyable;
                  state = members.state;
                };

                # A pair for the question of which name a destroy acts on
                # when the declaration changed after the apply. Their names
                # come from files the test rewrites in between.
                members.renamedTracked = {
                  type = providers.fixture.stateful_state_file;
                  state = members.state;
                  inputs.name = import ./destroy-renamed-tracked-name.nix;
                };

                members.renamedStateless = {
                  type = providers.local.file;
                  inputs.name = import ./destroy-renamed-stateless-name.nix;
                  inputs.contents = "renamed";
                };

                # A declaration whose type changes after the apply, so that
                # the test can show a destroy refusing it. The type comes from
                # a file the test rewrites in between.
                members.retyped =
                  let
                    declaredType = import ./destroy-retyped-type.nix;
                  in
                  {
                    type =
                      if declaredType == "memo" then providers.local.memo else providers.fixture.stateful_state_file;
                    state = members.state;
                    inputs =
                      if declaredType == "memo" then
                        { initialize_with = "retyped"; }
                      else
                        { name = "destroy-retyped.json"; };
                  };
              };

            # Test case: a state resource that is itself tracked.
            # `innerState` declares `outerState` as its state, so NixOps
            # has to apply `innerState` and record it in `outerState` before
            # using it to store state itself.
            members.nestedStateDeployment =
              { members, ... }:
              {
                members.outerState = {
                  type = providers.local.state_file;
                  inputs.name = "nested-state-outer.json";
                };

                members.innerState = {
                  type = providers.fixture.stateful_state_file;
                  state = members.outerState;
                  inputs.name = "nested-state-inner.json";
                  # Same value twice: innerState expects to be handed back what it wrote.
                  inputs.new_private_state = "STATE_PRIVATE_V1";
                  inputs.expect_own_private_state.value = "STATE_PRIVATE_V1";
                };

                members.thing = {
                  type = providers.local.memo;
                  state = members.innerState;
                  inputs.initialize_with = "thing-v1";
                };

                # Destroyed by the test.
                members.disposable = {
                  type = providers.fixture.private_state_echo;
                  state = members.innerState;
                  inputs.new_private_state = "DISPOSABLE_PRIVATE_V1";
                  # Asserted on destroy: the resource is handed the private
                  # state it wrote when it was created.
                  inputs.expected_prior.value = "DISPOSABLE_PRIVATE_V1";
                };
              };

            # Test case: a stateless resource whose provider answers with
            # private state, which NixOps4 has nowhere to keep.
            members.discardedPrivateStateDeployment = {
              members.thing = {
                type = providers.fixture.stateless_private_state;
                inputs.new_private_state = "DISCARDED_V1";
              };
            };

            # Test case: private-state persistence.
            # On first apply, private_state_echo stashes `new_private_state`
            # as the resource's private state via the resource protocol's
            # opaque `privateState` slot. On second apply (after changing
            # `new_private_state`), the provider asserts the prior private
            # state NixOps4 hands back equals `expected_prior`, so losing
            # the value anywhere along the way surfaces as a provider
            # diagnostic.
            members.privateStateDeployment =
              { members, ... }:
              {
                members.state = {
                  type = providers.local.state_file;
                  inputs.name = "private-state.json";
                };

                members.echo = {
                  type = providers.fixture.private_state_echo;
                  state = members.state;
                  inputs.new_private_state = "PRIVATE_STATE_TOKEN";
                };
              };

            # Test case: a state resource that refused the state event with an error,
            # to test how this data loss situation is reported.
            members.refusedStateEventDeployment =
              { members, ... }:
              {
                members.outerState = {
                  type = providers.local.state_file;
                  inputs.name = "refused-state-outer.json";
                };

                members.state = {
                  type = providers.fixture.stateful_state_file;
                  state = members.outerState;
                  inputs.name = "refused-state-inner.json";
                  inputs.refuse_state_event = true;
                };

                members.thing = {
                  type = providers.local.memo;
                  state = members.state;
                  inputs.initialize_with = "thing";
                };
              };

            # Test case: circular dependency between resources.
            # A's input depends on B's output, B's input depends on A's output.
            # Nix evaluation doesn't infinite loop because outputs are special thunks.
            # TaskTracker detects the cycle when resolving dependencies.
            members.circularDependency =
              { members, ... }:
              {
                members.stateFile = {
                  type = providers.local.state_file;
                  inputs.name = "circular-state.json";
                };

                members.resourceA = {
                  type = providers.local.memo;
                  state = members.stateFile;
                  inputs.initialize_with = members.resourceB.outputs.value;
                };

                members.resourceB = {
                  type = providers.local.memo;
                  state = members.stateFile;
                  inputs.initialize_with = members.resourceA.outputs.value;
                };
              };

            # Test case: structural dependency cycle.
            # The SET of members depends on a resource output that itself depends
            # on one of the conditional members. This creates a Nix-level cycle.
            members.structuralCycle =
              { members, ... }:
              {
                members = {
                  stateFile = {
                    type = providers.local.state_file;
                    inputs.name = "structural-cycle-state.json";
                  };

                  # This resource's input depends on a sibling member's output
                  selector = {
                    type = providers.local.memo;
                    state = members.stateFile;
                    inputs.initialize_with = members.inner.outputs.value;
                  };
                }
                // lib.optionalAttrs (members.selector.outputs.value == "enabled") {
                  # The members attr conditionally includes inner based on selector's output
                  # This creates a cycle: selector needs inner.outputs.value, but inner's
                  # existence depends on selector.outputs.value
                  inner = {
                    type = providers.local.memo;
                    state = members.stateFile;
                    inputs.initialize_with = "inner-value";
                  };
                };
              };
          };
      }
    );
}
