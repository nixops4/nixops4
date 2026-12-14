# Run with:
#   nix build .#checks.<system>.itest-nixops4-resources-local
{
  hello,
  jq,
  jsonschema,
  json-schema-catalog-rs,
  jsonSchemaCatalogs,
  nixops4,
  runCommand,
  inputs,
  stdenv,
  nix,
  formats,
  flake-in-a-bottle,
  die,
}:

let
  preEval =
    let
      outputs = (import ./flake/flake.nix).outputs (
        inputs
        // {
          nixops4 = inputs.self;
          self = outputs; # not super accurate
          null = throw "Tried to access null input";
        }
      );
    in
    outputs.nixops4;
in
runCommand "itest-nixops4-with-local"
  {
    providers = preEval.getProviders {
      system = stdenv.hostPlatform.system;
    };
    nativeBuildInputs = [
      nixops4
      jq
      jsonschema
      json-schema-catalog-rs
      jsonSchemaCatalogs.json-patch-schemastore
      hello
      nix
      die
    ];
  }
  ''
    # Each case should get its own subshell and should not depend on the cases
    # before it; shared setup belongs at the top. Some topics fall short of
    # that, which is to be resolved later.
    #
    # The headings only structure the log: h1 names a topic, h2 a case or a
    # step in one.
    hr() {
      echo -----------------------------------------------------------------------
    }
    h1() {
      echo
      hr
      echo "$@"
      hr
    }
    h2() {
      echo
      echo "$@"
      hr
    }

    h1 SETTING UP
    mkdir -p $out/logs

    export HOME=$(mktemp -d $TMPDIR/home.XXXXXX)
    # configure a relocated store
    store_data=$(mktemp -d $TMPDIR/store-data.XXXXXX)
    export NIX_REMOTE="$store_data"
    # export NIX_STORE="/nix/store?root=$store_data"
    # export NIX_STORE="/nix/store?real=$store_data"
    export NIX_BUILD_HOOK=
    export NIX_CONF_DIR=$store_data/etc
    export NIX_LOCALSTATE_DIR=$store_data/nix/var
    export NIX_LOG_DIR=$store_data/nix/var/log/nix
    export NIX_STATE_DIR=$store_data/nix/var/nix

    mkdir -p $NIX_CONF_DIR
    echo 'extra-experimental-features = flakes nix-command' > $store_data/etc/nix.conf
    echo 'substituters =' >> $store_data/etc/nix.conf

    # The state schema, with its JSON Patch references resolved, so that the
    # cases below can validate a `nixops4 state dump` against it.
    json-schema-catalog replace ${../../rust/nixops4-resource/state-schema-v0.json} \
      > $TMPDIR/state-schema-v0.json
    state_schema=$TMPDIR/state-schema-v0.json#/definitions/State

    cp -r --no-preserve=mode ${./flake}/ work
    cd work
    substituteInPlace flake.nix \
      --replace-fail '@nixpkgs@' ${inputs.nixpkgs} \
      --replace-fail '@nixops4@' ${flake-in-a-bottle} \
      --replace-fail '@flake-parts@' ${inputs.flake-parts} \
      --replace-fail '@system@' ${stdenv.hostPlatform.system} \
      ;

    (
      set -x
      # cat -n flake.nix

      cp ${
        (formats.json { }).generate "binaries.json" {
          inherit (inputs.self.packages.${stdenv.hostPlatform.system})
            nixops4-resources-local-release
            nixops4-resources-fixture-release
            ;
        }
      } binaries.json

      nix flake lock -vv

      nix eval .#nixops4._type --show-trace

      h1 NESTED MEMBERS LIST

      h2 "Root (no arg): default is root, not a segment named '(root)'"
      # Regression test: previously the clap default for `path` was
      # `default_value_t = ComponentPath::root()`, which round-tripped through
      # Display+FromStr and turned into a single-segment path `["(root)"]`,
      # causing eval to look up a nonexistent `(root)` attribute.
      nixops4 members list --show-trace > actual.txt
      # The set of root members is large; assert at least one known one and
      # that no line equals the literal '(root)'.
      grep -qxF myDeployment actual.txt
      ! grep -qxF '(root)' actual.txt
      rm -f actual.txt

      h2 "Single-level nesting: nestedDeployment.frontend"
      nixops4 members list nestedDeployment.frontend --show-trace > actual.txt
      printf '%s\n' assets staticVersion webConfig webVersion | sort > expected.txt
      sort actual.txt > actual_sorted.txt
      diff expected.txt actual_sorted.txt

      h2 "Deeper nesting: nestedDeployment.frontend.assets"
      nixops4 members list nestedDeployment.frontend.assets --show-trace > actual.txt
      printf '%s\n' assetConfig assetVersion | sort > expected.txt
      sort actual.txt > actual_sorted.txt
      diff expected.txt actual_sorted.txt

      h2 "--verbose does not print the evaluator protocol"
      nixops4 members list nestedDeployment.frontend.assets --verbose > /dev/null 2> verbose.log
      # --verbose took effect in this run
      [[ "setting up verbose logging" == "$(head -n 1 verbose.log)" ]]
      sed 's/\x1b\[[0-9;]*m//g' verbose.log > verbose-plain.log
      grep -E '^(sending|received): ' verbose-plain.log > actual.txt || true
      diff /dev/null actual.txt
      mv verbose.log $out/logs/members-list-verbose.stderr

      h2 "--debug-eval-protocol prints the evaluator protocol"
      nixops4 members list nestedDeployment.frontend.assets --debug-eval-protocol > /dev/null 2> protocol.log
      sed 's/\x1b\[[0-9;]*m//g' protocol.log > protocol-plain.log
      grep -q '^sending: ' protocol-plain.log
      grep -q '^received: ' protocol-plain.log
      rm -f verbose-plain.log protocol.log protocol-plain.log

      h2 "Error case: nonexistent nested path"
      (
        set +e
        nixops4 members list nestedDeployment.nonExistentPath --show-trace 2> err.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code" >&2
          exit 1
        fi
        set -e
        grep -F "Failed to resolve path 'nestedDeployment.nonExistentPath'" err.log
        grep "attribute.*nonExistentPath.*not found" err.log
      )

      mv err.log $out/logs/members-list-nonexistent.stderr

      h2 "Error case: path resolves to resource not composite"
      (
        set +e
        nixops4 members list statefulDeployment.state --show-trace 2> err.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code" >&2
          exit 1
        fi
        set -e
        grep -F "Failed to resolve path 'statefulDeployment.state'" err.log
        grep -F "Expected composite at statefulDeployment.state, but found resource" err.log
      )

      mv err.log $out/logs/members-list-resource-not-composite.stderr
      rm -f actual.txt actual_sorted.txt expected.txt

      h1 BASIC STATELESS DEPLOYMENT

      nixops4 apply -v myDeployment --show-trace

      test -f file.txt
      [[ "Hallo wereld" == "$(cat file.txt)" ]]
      rm file.txt
    )

    h1 FAILING DEPLOYMENT
    (
      set -x
      (
        set +e;
        nixops4 apply -v failingDeployment --show-trace > failing.stdout 2> failing.stderr
        [[ $? == 1 ]]
      )
      [[ ! -s failing.stdout ]]
      [[ ! -e file.txt ]]

      grep -F 'oh no, this and that failed' failing.stderr
      grep -F 'Failed to create stateless resource failingDeployment.hello' failing.stderr
      mv failing.stderr $out/logs/failing-deployment.stderr
      rm -f failing.stdout
    )

    h1 STATEFUL DEPLOYMENT
    (
      set -x
      # Test stateful deployment
      echo "=== Testing stateful deployment ==="

      # First apply with version 1
      nixops4 apply -v statefulDeployment --show-trace

      # Check that files were created
      test -f initial-version.md
      test -f current-version.md
      test -f nixops4-state.json

      # Check content of initial version file
      grep -F "My initial version: 1" initial-version.md
      grep -F "We're now at version 1." current-version.md

      # Check state file exists and has content
      [[ -s nixops4-state.json ]]

      # Update currentVersion to 2 in the flake
      sed -i 's/currentVersion = 1;/currentVersion = 2;/' flake.nix

      # Apply again with version 2
      nixops4 apply -v statefulDeployment --show-trace

      # Check that initial version remains 1 (memo resource preserves initial state)
      grep -F "My initial version: 1" initial-version.md

      # But current version file should show 2
      grep -F "We're now at version 2." current-version.md

      # State file should still exist
      test -f nixops4-state.json
    )
    # Show state file contents
    h2 nixops4-state.json
    cat nixops4-state.json
    hr

    h2 "Test file recreation after deletion"
    (
      set -x
      # Backup state file to verify it remains identical
      cp nixops4-state.json nixops4-state.json.backup

      # Remove the generated files (but keep state file)
      rm -f initial-version.md current-version.md

      # Verify files are gone
      [[ ! -f initial-version.md ]]
      [[ ! -f current-version.md ]]

      # Apply again - should recreate the missing files
      nixops4 apply -v statefulDeployment --show-trace

      # Verify files were recreated with correct content
      test -f initial-version.md
      test -f current-version.md
      grep -F "My initial version: 1" initial-version.md
      grep -F "We're now at version 2." current-version.md

      # State should be identical - no changes should have occurred
      test -f nixops4-state.json
      diff nixops4-state.json nixops4-state.json.backup

      # Clean up backup
      rm nixops4-state.json.backup
    )

    h2 "Test skip when inputs unchanged"
    (
      set -x
      # Re-apply with unchanged inputs; the skip optimization should fire
      nixops4 apply statefulDeployment --show-trace 2> skip-stderr.log
      grep -qF "inputs unchanged" skip-stderr.log || {
        echo "FAIL: expected 'inputs unchanged' in stderr"
        cat skip-stderr.log
        exit 1
      }
      mv skip-stderr.log $out/logs/skip-update.stderr
    )

    h2 "Test update when inputs changed"
    (
      set -x
      # Change currentVersion back to 1 (it was set to 2 earlier)
      sed -i 's/currentVersion = 2;/currentVersion = 1;/' flake.nix
      # Re-apply with -v to capture debug output
      nixops4 apply -v statefulDeployment --show-trace 2> update-stderr.log
      grep -qF "inputs changed" update-stderr.log || {
        echo "FAIL: expected 'inputs changed' in stderr"
        cat update-stderr.log
        exit 1
      }
      mv update-stderr.log $out/logs/update-inputs-changed.stderr
    )

    (
      set -x
      # Clean up
      rm -f initial-version.md current-version.md nixops4-state.json
    )

    h1 UNREFERENCED NESTED COMPOSITE
    (
      set -x
      echo "=== Testing unreferenced nested composite ==="

      # An apply creates every declared resource, and lists them all before it
      # creates the first one.
      nixops4 apply -v unreferencedNesting --show-trace > unreferenced.stdout 2> unreferenced.stderr
      [[ ! -s unreferenced.stdout ]]

      # Verify state file was created
      test -f unreferenced-nesting-state.json

      # The parent resource should be applied
      grep -E "parentResource.*parent-value" unreferenced.stderr

      # The nested composite's orphanedResource should ALSO be applied
      grep -E "orphanedResource.*orphan-value" unreferenced.stderr

      # Verify that resources are listed BEFORE any are created
      # Get line numbers for key events
      first_listing=$(grep -n "will be applied" unreferenced.stderr | head -1 | cut -d: -f1)
      first_create=$(grep -n "creating resource" unreferenced.stderr | head -1 | cut -d: -f1)
      echo "First listing at line $first_listing, first create at line $first_create"
      [[ $first_listing -lt $first_create ]] || {
        echo "ERROR: Resources should be listed before being created"
        exit 1
      }

      # Verify that the orphan resource is listed in the "will be applied" section
      # Extract lines between first "will be applied" and first "creating resource"
      sed -n "''${first_listing},''${first_create}p" unreferenced.stderr > listing-section.log
      # In the unified model, the path is orphan/orphanedResource (nested composite member)
      grep -qE "orphan[./]orphanedResource|orphanedResource" listing-section.log || {
        echo "ERROR: orphan/orphanedResource should appear in the listing section before any resources are created"
        cat listing-section.log
        exit 1
      }
      rm -f listing-section.log

      # Clean up
      mv unreferenced.stderr $out/logs/unreferenced-nesting.stderr
      rm -f unreferenced.stdout unreferenced-nesting-state.json
    )

    h1 STRUCTURAL DEPENDENCY: CONDITIONAL COMPOSITES
    (
      set -x
      echo "=== Testing structural dependency on members attribute ==="

      # This deployment has a conditional composite whose existence
      # depends on a resource output. ListMembers will detect a
      # structural dependency when determining which composites exist.
      nixops4 apply -v structuralDeploymentsAttr --show-trace > structural-deployments.stdout 2> structural-deployments.stderr
      [[ ! -s structural-deployments.stdout ]]

      # Verify state file was created
      test -f structural-deployments-state.json

      # The selector resource should be applied with value "enabled"
      grep -E 'selector.*enabled' structural-deployments.stderr

      # The conditionalChild composite's childResource should be applied
      grep -E 'childResource.*child-value' structural-deployments.stderr

      # Clean up
      mv structural-deployments.stderr $out/logs/structural-deployments-attr.stderr
      rm -f structural-deployments.stdout structural-deployments-state.json
    )

    h1 "STRUCTURAL DEPENDENCY: NAMES THE BLOCKED ANCESTOR, NOT THE FULL PATH"
    (
      set -x
      echo "=== Testing that resolving a deeper path under a blocked ancestor names the ancestor ==="

      # With the state file gone (previous block), selector's value is
      # unresolved again, so childResource's own existence is a structural
      # dependency once more. Ask for a path one segment deeper than the
      # blocked ancestor: the failure has to name childResource itself, not
      # just the full, deeper path this command was given.
      (
        set +e
        nixops4 members list structuralDeploymentsAttr.conditionalChild.childResource.extra --show-trace 2> ancestor-err.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code" >&2
          exit 1
        fi
      )

      grep -F "Failed to resolve path 'structuralDeploymentsAttr.conditionalChild.childResource.extra' for members list" ancestor-err.log
      grep -F "while resolving 'structuralDeploymentsAttr.conditionalChild.childResource'" ancestor-err.log
      grep -F "Structural dependency while loading member 'structuralDeploymentsAttr.conditionalChild.childResource'" ancestor-err.log

      mv ancestor-err.log $out/logs/ancestor-blocked.stderr
    )

    h1 STRUCTURAL DEPENDENCY: CONDITIONAL RESOURCES IN COMPOSITE
    (
      set -x
      echo "=== Testing structural dependency on resources within composite ==="

      # This deployment has a nested composite whose resources
      # conditionally exist based on a parent resource output.
      nixops4 apply -v structuralResourcesAttr --show-trace > structural-resources.stdout 2> structural-resources.stderr
      [[ ! -s structural-resources.stdout ]]

      # Verify state file was created
      test -f structural-resources-state.json

      # The selector resource should be applied with value "enabled"
      grep -E 'selector.*enabled' structural-resources.stderr

      # The child's conditionalResource should be applied
      grep -E 'conditionalResource.*conditional-value' structural-resources.stderr

      # Clean up
      mv structural-resources.stderr $out/logs/structural-resources-attr.stderr
      rm -f structural-resources.stdout structural-resources-state.json
    )

    h1 DYNAMIC MEMBER KIND
    (
      set -x
      echo "=== Testing dynamic member kind based on resource output ==="

      # This deployment has a member whose KIND (resource vs composite)
      # depends on a resource output. LoadMember needs to resolve the
      # dependency to determine if it's loading a resource or composite.
      nixops4 apply -v dynamicKind --show-trace > dynamic-kind.stdout 2> dynamic-kind.stderr
      [[ ! -s dynamic-kind.stdout ]]

      # Verify state file was created
      test -f dynamic-kind-state.json

      # The selector resource should be applied with value "resource"
      grep -E 'selector.*resource' dynamic-kind.stderr

      # Since selector outputs "resource", dynamicMember should be a resource
      # and contain "I am a resource"
      grep -E 'dynamicMember.*I am a resource' dynamic-kind.stderr

      # Clean up
      mv dynamic-kind.stderr $out/logs/dynamic-kind.stderr
      rm -f dynamic-kind.stdout dynamic-kind-state.json
    )

    h1 NESTED COMPOSITES
    (
      set -x
      echo "=== Testing nested composites ==="
      
      # Apply nestedDeployment
      nixops4 apply -v nestedDeployment --show-trace
      
      # Verify state file was created
      test -f nested-parent-state.json
      
      # The memos have the values that their dependencies give them, at each
      # level of nesting.
      nested_values_are_v1='
        let
          nested = (builtins.fromJSON (builtins.readFile ./nested-state.json)).deployments.nestedDeployment;
          frontend = nested.deployments.frontend;
          backend = nested.deployments.backend;
        in
        assert nested.resources.parentVersion.output_properties.value == "v1.0.0";
        assert nested.resources.parentConfig.output_properties.value == "production";
        assert frontend.resources.staticVersion.output_properties.value == "nested-static-v1";
        assert frontend.resources.webVersion.output_properties.value == "frontend-v1.0.0";
        assert frontend.deployments.assets.resources.assetVersion.output_properties.value == "assets-frontend-v1.0.0";
        assert backend.resources.apiConfig.output_properties.value == "backend-production-frontend-frontend-v1.0.0";
        assert backend.deployments.database.resources.dbVersion.output_properties.value == "db-api-v1.0.0";
        assert nested.resources.deploymentSummary.output_properties.value == "parent:v1.0.0|static:nested-static-v1|frontend:frontend-v1.0.0|backend:api-v1.0.0|assets:assets-frontend-v1.0.0|db:db-api-v1.0.0";
        "ok"
      '
      nixops4 state dump nestedDeployment.parentState --show-trace > nested-state.json
      jv "$state_schema" nested-state.json
      nix eval --impure --raw --expr "$nested_values_are_v1"

      echo "=== Testing state persistence in nested composites ==="

      # Verify sed patterns exist before replacing (sanity check for test setup)
      grep -q 'inputs.initialize_with = "v1.0.0"' flake.nix || {
        echo "ERROR: Test setup broken - pattern 'inputs.initialize_with = \"v1.0.0\"' not found in flake.nix"
        exit 1
      }
      grep -q 'inputs.initialize_with = "nested-static-v1"' flake.nix || {
        echo "ERROR: Test setup broken - pattern 'inputs.initialize_with = \"nested-static-v1\"' not found in flake.nix"
        exit 1
      }

      # Update parent version AND a nested resource's input directly
      sed -i 's/inputs.initialize_with = "v1.0.0"/inputs.initialize_with = "v2.0.0"/' flake.nix
      sed -i 's/inputs.initialize_with = "nested-static-v1"/inputs.initialize_with = "nested-static-v2"/' flake.nix

      # Apply again
      nixops4 apply -v nestedDeployment --show-trace > nested-output2.stdout 2> nested-output2.stderr
      [[ ! -s nested-output2.stdout ]]

      # A memo keeps its first value. The two inputs changed, and no value
      # did, at any level of nesting.
      nixops4 state dump nestedDeployment.parentState --show-trace > nested-state.json
      nix eval --impure --raw --expr "$nested_values_are_v1"

      # Clean up
      mv nested-output2.stderr $out/logs/nested-composite-update.stderr
      rm -f nested-output2.stdout nested-parent-state.json nested-state.json
    )

    h1 "ERROR HANDLING: AN EVALUATION ERROR SAYS WHAT NIXOPS4 ASKED FOR"
    (
      set -x
      # Each deployment throws in a different place, to cover the context
      # nixops4 adds to what the evaluator answers.
      # Arg 1: deployment, subsequent args: strings that must occur on stderr.
      assert_eval_error() {
        local deployment="$1"
        shift
        local log="eval-error-$deployment.stderr"
        (
          set +e
          nixops4 apply -v "$deployment" --show-trace > /dev/null 2> "$log"
          [[ $? != 0 ]]
        )
        local expected
        for expected in "$@"; do
          grep -F "$expected" "$log" || { cat "$log"; exit 1; }
        done
        mv "$log" "$out/logs/$log"
      }

      assert_eval_error evalErrorInMember \
        "while evaluating the kind of member evalErrorInMember.bad:" boom-member
      # A throwing `type` surfaces through the kind request as well, because
      # the module system forces the member's `_export` to answer it.
      assert_eval_error evalErrorInType \
        "while evaluating the kind of member evalErrorInType.bad:" boom-type
      assert_eval_error evalErrorInState \
        "while evaluating the provider of resource evalErrorInState.bad:" boom-state
      assert_eval_error evalErrorListMembers \
        "while evaluating the members of evalErrorListMembers:" boom-list-members
      assert_eval_error evalErrorInInputs \
        "while evaluating the inputs of resource evalErrorInInputs.bad:" boom-inputs
      assert_eval_error evalErrorInInputValue \
        "while evaluating input 'executable' of resource evalErrorInInputValue.bad:" boom-input-value
    )

    h1 ERROR HANDLING: STATE POINTS TO COMPOSITE
    (
      set -x
      echo "=== Testing error when state points to composite instead of resource ==="

      # This deployment has a resource whose state reference points to a
      # nested composite instead of a resource. get_resource_id should fail.
      (
        set +e
        nixops4 apply -v statePointsToComposite --show-trace 3>&1 1>&2 2>&3 | tee state-composite-err.log
        exit_code=$?
        [[ $exit_code != 0 ]] || {
          echo "ERROR: Expected apply to fail but it succeeded"
          exit 1
        }
      )

      grep -F "Invalid state reference 'statePointsToComposite.nestedComposite' for resource statePointsToComposite.badResource" state-composite-err.log || {
        echo "ERROR: Expected the state reference error to name the resource"
        cat state-composite-err.log
        exit 1
      }

      # Clean up
      mv state-composite-err.log $out/logs/state-points-to-composite.stderr
    )

    h1 ERROR HANDLING: STATE POINTS TO NONEXISTENT MEMBER
    (
      set -x
      echo "=== Testing error when state points to nonexistent member ==="

      # This deployment has a resource whose state reference points to a
      # member that doesn't exist.
      (
        set +e
        nixops4 apply -v statePointsToNonexistent --show-trace 3>&1 1>&2 2>&3 | tee state-nonexistent-err.log
        exit_code=$?
        [[ $exit_code != 0 ]] || {
          echo "ERROR: Expected apply to fail but it succeeded"
          exit 1
        }
      )

      grep -F "Error while loading member 'statePointsToNonexistent.nonExistentMember'" state-nonexistent-err.log || {
        echo "ERROR: Expected the error to name the member that could not be loaded"
        cat state-nonexistent-err.log
        exit 1
      }

      grep -F "Invalid state reference 'statePointsToNonexistent.nonExistentMember' for resource statePointsToNonexistent.badResource" state-nonexistent-err.log || {
        echo "ERROR: Expected the state reference error to name the resource"
        cat state-nonexistent-err.log
        exit 1
      }

      # Clean up
      mv state-nonexistent-err.log $out/logs/state-points-to-nonexistent.stderr
    )

    h1 ERROR HANDLING: STATE IN NONEXISTENT COMPOSITE
    (
      set -x
      echo "=== Testing error when state path traverses a resource as if it were a composite ==="

      # This deployment has a resource whose state reference tries to access
      # a child of a resource (treating it as a composite).
      (
        set +e
        nixops4 apply -v stateInNonexistentComposite --show-trace 3>&1 1>&2 2>&3 | tee state-bad-path-err.log
        exit_code=$?
        [[ $exit_code != 0 ]] || {
          echo "ERROR: Expected apply to fail but it succeeded"
          exit 1
        }
      )

      # One grep for both halves, so a line inserted between them fails it.
      grep -F "Invalid state reference 'stateInNonexistentComposite.simpleResource.child' for resource stateInNonexistentComposite.badResource: Expected composite at stateInNonexistentComposite.simpleResource, but found resource" state-bad-path-err.log || {
        echo "ERROR: Expected the state reference error to name the resource"
        cat state-bad-path-err.log
        exit 1
      }

      # Clean up
      mv state-bad-path-err.log $out/logs/state-in-nonexistent-composite.stderr
    )

    h1 ERROR HANDLING: STATE REFERS TO A RESOURCE THAT IS NOT A STATE RESOURCE
    (
      set -x
      echo "=== Testing error when the state attribute refers to a resource that is not a state resource ==="

      (
        set +e
        nixops4 apply -v stateIsNotAStateResource 3>&1 1>&2 2>&3 | tee state-not-store-err.log
        exit_code=$?
        [[ $exit_code != 0 ]] || {
          echo "ERROR: Expected apply to fail but it succeeded"
          exit 1
        }
      )

      grep -F "Resource stateIsNotAStateResource.plainFile is of type 'file', which does not store state. Use a resource of a type documented with \"Stores State: Yes\", which a resource type declares by setting \`providesState = true\`." state-not-store-err.log || {
        echo "ERROR: Expected the error to name the resource and its type"
        cat state-not-store-err.log
        exit 1
      }

      grep -F "Could not use 'stateIsNotAStateResource.plainFile' as the state of resource stateIsNotAStateResource.badResource" state-not-store-err.log || {
        echo "ERROR: Expected the error to name the resource that references it"
        cat state-not-store-err.log
        exit 1
      }

      # Clean up
      mv state-not-store-err.log $out/logs/state-is-not-a-state-resource.stderr
    )

    h1 ERROR HANDLING: CIRCULAR DEPENDENCY
    (
      set -x
      echo "=== Testing circular dependency detection ==="

      # This deployment has resourceA depending on resourceB's output,
      # and resourceB depending on resourceA's output.
      # TaskTracker should detect the cycle.
      (
        set +e
        nixops4 apply circularDependency > circular.stdout 2> circular.stderr
        exit_code=$?
        [[ $exit_code != 0 ]] || {
          echo "ERROR: Expected apply to fail but it succeeded"
          exit 1
        }
        set -e
        [[ ! -s circular.stdout ]]
        grep -A100 "^nixops4 error:" circular.stderr > circular-err.log
      )

      # Verify we get the exact cycle error message.
      # The cycle can start from either resource (nondeterministic), so accept both.
      actual=$(cat circular-err.log)

      expected_a='nixops4 error: Cycle detected: Apply resource circularDependency.resourceA ->
    Get resource input value for resource circularDependency.resourceA input initialize_with ->
    Get resource output value from resource circularDependency.resourceB property value ->
    Apply resource circularDependency.resourceB ->
    Get resource input value for resource circularDependency.resourceB input initialize_with ->
    Get resource output value from resource circularDependency.resourceA property value ->
    Apply resource circularDependency.resourceA'

      expected_b='nixops4 error: Cycle detected: Apply resource circularDependency.resourceB ->
    Get resource input value for resource circularDependency.resourceB input initialize_with ->
    Get resource output value from resource circularDependency.resourceA property value ->
    Apply resource circularDependency.resourceA ->
    Get resource input value for resource circularDependency.resourceA input initialize_with ->
    Get resource output value from resource circularDependency.resourceB property value ->
    Apply resource circularDependency.resourceB'

      if [[ "$actual" != "$expected_a" ]] && [[ "$actual" != "$expected_b" ]]; then
        echo "ERROR: Cycle error message doesn't match either expected variation"
        echo "=== Actual ==="
        echo "$actual"
        echo "=== Expected (variation A) ==="
        echo "$expected_a"
        echo "=== Expected (variation B) ==="
        echo "$expected_b"
        exit 1
      fi

      # Clean up
      mv circular.stderr $out/logs/circular-dependency.stderr
      rm -f circular.stdout circular-err.log
    )

    h1 ERROR HANDLING: STRUCTURAL DEPENDENCY CYCLE
    (
      set -x
      echo "=== Testing cycle involving structural dependency ==="

      # This deployment has a cycle at the Nix level:
      # - selector's input depends on inner.outputs.value (sibling member)
      # - The members attr includes a conditional that depends on selector.outputs.value
      # - This creates infinite recursion when evaluating members
      # The cycle is caught by Nix (not Rust) because the expression is recursive.
      (
        set +e
        nixops4 apply structuralCycle > structural-cycle.stdout 2> structural-cycle.stderr
        exit_code=$?
        [[ $exit_code != 0 ]] || {
          echo "ERROR: Expected apply to fail but it succeeded"
          exit 1
        }
        set -e
        [[ ! -s structural-cycle.stdout ]]
      )

      # Verify we get an error (Nix-level recursion or evaluation error)
      grep -qE "infinite recursion|Evaluation error|Cycle detected" structural-cycle.stderr || {
        echo "ERROR: Expected recursion/cycle/evaluation error"
        cat structural-cycle.stderr
        exit 1
      }

      # Clean up
      mv structural-cycle.stderr $out/logs/structural-cycle.stderr
      rm -f structural-cycle.stdout
    )

    h1 PRIVATE STATE PERSISTENCE
    (
      set -x
      echo "=== Testing privateState round-trip across apply cycles ==="

      # First apply: create the echo resource, which stashes
      # "PRIVATE_STATE_TOKEN" as its opaque private state via the
      # resource protocol's `privateState` slot.
      nixops4 apply -v privateStateDeployment --show-trace

      test -f private-state.json

      # The state must contain the private state under the resource, not only
      # its input properties.
      nixops4 state dump privateStateDeployment.state --show-trace > private-state-dump.json
      jv "$state_schema" private-state-dump.json
      jq -e '.deployments.privateStateDeployment.resources.echo.private_state == "PRIVATE_STATE_TOKEN"' \
        private-state-dump.json

      # Change inputs so nixops4 issues an Update: rotate to a new value, and
      # have the fixture provider assert that the prior private state is the
      # token from the previous cycle. The provider does that assertion: with
      # a wrong prior value the apply would fail with
      # `expected private state ..., got ...`.
      sed -i \
        -e 's|inputs.new_private_state = "PRIVATE_STATE_TOKEN";|inputs.new_private_state = "PRIVATE_STATE_TOKEN_V2"; inputs.expected_prior.value = "PRIVATE_STATE_TOKEN";|' \
        flake.nix

      # Preserve stderr on the terminal (so failure detail is visible
      # in the build log) while also teeing it to a file.
      nixops4 apply -v privateStateDeployment --show-trace 2> >(tee private-state-update.stderr >&2)

      # The changed inputs have to take the update path, because the skip path
      # would carry the private state without the provider ever seeing it.
      # This is a debug log, which `-v` above turns on.
      grep -F "Updating resource privateStateDeployment.echo" private-state-update.stderr

      # The apply succeeding already proved that the fixture saw the correct
      # prior state; this pins down the write side, that nixops4 persisted
      # the private state from the update.
      nixops4 state dump privateStateDeployment.state --show-trace > private-state-dump-v2.json
      jq -e '.deployments.privateStateDeployment.resources.echo.private_state == "PRIVATE_STATE_TOKEN_V2"' \
        private-state-dump-v2.json

      # A provider clears its private state by answering `null`, which the
      # protocol requires it to spell out. After that the state contains none.
      sed -i \
        -e 's|inputs.new_private_state = "PRIVATE_STATE_TOKEN_V2"; inputs.expected_prior.value = "PRIVATE_STATE_TOKEN";|inputs.expected_prior.value = "PRIVATE_STATE_TOKEN_V2";|' \
        flake.nix

      nixops4 apply -v privateStateDeployment --show-trace

      nixops4 state dump privateStateDeployment.state --show-trace > private-state-dump-v3.json
      jq -e '.deployments.privateStateDeployment.resources.echo | has("private_state") | not' \
        private-state-dump-v3.json

      mv private-state-update.stderr $out/logs/private-state-update.stderr
      rm -f private-state.json private-state-dump.json private-state-dump-v2.json \
        private-state-dump-v3.json
    )

    h1 "PRIVATE STATE WITH NOWHERE TO GO"
    (
      set -x
      # A provider should not answer a stateless create with private state,
      # but if it does, NixOps4 cannot keep that state, so it must warn.
      nixops4 apply -v discardedPrivateStateDeployment --show-trace \
        2> discarded-private-state.stderr || {
        cat discarded-private-state.stderr
        exit 1
      }

      grep -F "Provider for discardedPrivateStateDeployment.thing returned private state for a resource without state" \
        discarded-private-state.stderr || {
        cat discarded-private-state.stderr
        exit 1
      }

      mv discarded-private-state.stderr $out/logs/discarded-private-state.stderr
    )

    h1 NESTED STATE RESOURCES
    (
      set -x
      echo "=== Testing a state resource that is itself tracked ==="

      nixops4 apply -v nestedStateDeployment --show-trace

      test -f nested-state-outer.json
      test -f nested-state-inner.json

      # outerState must have tracked innerState as a resource.
      nixops4 state dump nestedStateDeployment.outerState --show-trace > nested-state-outer-dump.json
      jq -e '.deployments.nestedStateDeployment.resources.innerState.type == "stateful_state_file"' \
        nested-state-outer-dump.json

      # outerState must also record the private state that innerState wrote
      # for itself.
      jq -e '.deployments.nestedStateDeployment.resources.innerState.private_state == "STATE_PRIVATE_V1"' \
        nested-state-outer-dump.json

      # The memo declared innerState as its state, so its state is in innerState.
      jq -e '.deployments.nestedStateDeployment.resources.thing.input_properties.initialize_with == "thing-v1"' \
        nested-state-inner.json

      h2 "Re-apply with unchanged inputs"
      # Unchanged inputs take the skip path, which has to carry the private
      # state that was read back from outerState.
      nixops4 apply -v nestedStateDeployment --show-trace

      h2 "Read-only: state dump reads the nested state resource"
      # `state dump` reaches innerState through RunState's read-only branch,
      # which has to retrieve innerState's own private state from outerState
      # rather than passing none.
      nixops4 state dump nestedStateDeployment.innerState --show-trace > nested-state-dump.json
      jq -e '.deployments.nestedStateDeployment.resources.thing.input_properties.initialize_with == "thing-v1"' \
        nested-state-dump.json

      h2 "Destroy a resource that innerState tracks"
      # Destroy opens innerState on a path of its own, so it too has to hand
      # innerState the private state it last wrote.
      nixops4 resource destroy nestedStateDeployment.disposable --show-trace

      jq -e '.deployments.nestedStateDeployment.resources | has("disposable") | not' \
        nested-state-inner.json

      mv nested-state-dump.json $out/logs/nested-state-dump.json
      rm -f nested-state-outer.json nested-state-inner.json nested-state-outer-dump.json
    )

    h1 "ERROR HANDLING: A STATE RESOURCE REFUSES THE EVENT"
    (
      set -x
      # The resource is created and then cannot be recorded, which is the
      # one case where NixOps4 has lost information the user needs.
      (
        set +e
        nixops4 apply -v refusedStateEventDeployment --show-trace 2> refused-state-event.stderr
        [[ $? != 0 ]]
      )

      grep -F "refusing the state event, as the deployment asked" refused-state-event.stderr || {
        echo "ERROR: Expected the provider's refusal"
        cat refused-state-event.stderr
        exit 1
      }

      grep -F "DATA LOSS: Failed to save state update for resource 'refusedStateEventDeployment.thing' (type: memo)" refused-state-event.stderr || {
        echo "ERROR: Expected the data-loss report to name the resource and its type"
        cat refused-state-event.stderr
        exit 1
      }

      mv refused-state-event.stderr $out/logs/refused-state-event.stderr
      rm -f refused-state-outer.json refused-state-inner.json
    )

    h1 "RENAMING AN UNTRACKED FILE"
    (
      set -x
      # A file's `name` is a mutable identity.
      # In this test, the file is untracked, so there is no state
      # of the old one to rename from, and the provider can only upsert.
      # The new name is created and the old file is left behind.
      # See "Changing a Declaration" in doc/manual/src/concept/resource.md.

      nixops4 apply -v renameDeployment --show-trace
      [[ "untracked" == "$(cat rename-stateless-before.txt)" ]]

      echo '"rename-stateless-after.txt"' > rename-stateless-name.nix
      nixops4 apply -v renameDeployment --show-trace

      [[ "untracked" == "$(cat rename-stateless-after.txt)" ]]
      # Orphaned rather than renamed. Not great, but expected.
      [[ -f rename-stateless-before.txt ]]

      rm -f rename-stateless-before.txt rename-stateless-after.txt
    )

    h1 "RENAMING A TRACKED FILE"
    (
      set -x
      # The tracked case of "Changing a Declaration" in
      # doc/manual/src/concept/resource.md: the state records the previous
      # name, so the provider renames the file it made.

      nixops4 apply -v renameTrackedDeployment --show-trace
      [[ "tracked" == "$(cat rename-tracked-before.txt)" ]]

      echo '"rename-tracked-after.txt"' > rename-tracked-name.nix
      nixops4 apply -v renameTrackedDeployment --show-trace

      [[ "tracked" == "$(cat rename-tracked-after.txt)" ]]
      [[ ! -e rename-tracked-before.txt ]]

      # The state follows the rename, which is what a later destroy goes by.
      nixops4 state dump renameTrackedDeployment.state --show-trace > rename-tracked-dump.json
      jq -e '.deployments.renameTrackedDeployment.resources.tracked.input_properties.name == "rename-tracked-after.txt"' \
        rename-tracked-dump.json

      nixops4 resource destroy renameTrackedDeployment.tracked --show-trace
      [[ ! -e rename-tracked-after.txt ]]

      nixops4 state dump renameTrackedDeployment.state --show-trace > rename-tracked-dump.json
      jq -e '.deployments.renameTrackedDeployment.resources | has("tracked") | not' \
        rename-tracked-dump.json

      rm -f rename-tracked-state.json rename-tracked-dump.json
    )

    h2 "A tracked file that is gone is not made again"
    (
      set -x
      # The state says this resource made the file, so an update does not
      # treat its absence as a file to create.

      echo '"rename-tracked-before.txt"' > rename-tracked-name.nix
      nixops4 apply -v renameTrackedDeployment --show-trace
      rm rename-tracked-before.txt

      # Changed contents, so that an update is sent at all.
      echo '"tracked again"' > rename-tracked-contents.nix
      (
        set +e
        nixops4 apply -v renameTrackedDeployment --show-trace 2> tracked-gone-update.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code" >&2
          exit 1
        fi
        set -e
        grep -F "Could not update rename-tracked-before.txt, because it does not exist" tracked-gone-update.log
      )
      echo '"tracked"' > rename-tracked-contents.nix
      [[ ! -e rename-tracked-before.txt ]]

      mv tracked-gone-update.log $out/logs/tracked-file-gone-update.stderr
      rm -f rename-tracked-state.json
    )

    h1 "A TRACKED STATE FILE FOLLOWS ITS NAME"
    (
      set -x
      # `innerState` is a state file that is tracked by `outerState`, so
      # `outerState` says which name it had, and the state it contains moves
      # with it.

      echo '"tracked-inner-state.json"' > tracked-inner-name.nix
      nixops4 apply -v trackedStateFile --show-trace
      [[ -f tracked-inner-state.json ]]
      nixops4 state dump trackedStateFile.innerState --show-trace > tracked-dump.json
      jq -e '.deployments.trackedStateFile.resources | has("thing")' tracked-dump.json

      echo '"tracked-inner-moved.json"' > tracked-inner-name.nix
      nixops4 apply -v trackedStateFile --show-trace

      [[ ! -e tracked-inner-state.json ]]
      [[ -f tracked-inner-moved.json ]]
      # The state went with the file, rather than a new, empty state file
      # saying `thing` was never applied.
      nixops4 state dump trackedStateFile.innerState --show-trace > tracked-dump.json
      jq -e '.deployments.trackedStateFile.resources | has("thing")' tracked-dump.json

      # The file at the new name was created outside the deployment, so
      # `innerState` must not replace it.
      echo in the way > tracked-inner-busy.json
      echo '"tracked-inner-busy.json"' > tracked-inner-name.nix
      (
        set +e
        nixops4 apply -v trackedStateFile --show-trace 2> tracked-busy.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code" >&2
          exit 1
        fi
        set -e
        grep -F "Could not move tracked-inner-moved.json to tracked-inner-busy.json, because tracked-inner-busy.json already exists" tracked-busy.log
      )
      [[ "in the way" == "$(cat tracked-inner-busy.json)" ]]
      [[ -f tracked-inner-moved.json ]]

      echo '"tracked-inner-state.json"' > tracked-inner-name.nix
      mv tracked-busy.log $out/logs/tracked-state-file-busy.stderr
      rm -f tracked-inner-moved.json tracked-inner-busy.json tracked-outer-state.json tracked-dump.json
    )

    h1 "A TRACKED STATE FILE IS NOT CREATED OVER A FILE THAT ALREADY EXISTS"
    (
      set -x
      # The create is about to record the file as this resource's, and a file
      # already at that path was not created by it.

      echo in the way > tracked-taken-state.json
      (
        set +e
        nixops4 apply -v trackedStateFileTaken --show-trace 2> taken.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code" >&2
          exit 1
        fi
        set -e
        grep -F "Could not create tracked-taken-state.json, because it already exists" taken.log
      )
      [[ "in the way" == "$(cat tracked-taken-state.json)" ]]

      mv taken.log $out/logs/tracked-state-file-taken.stderr
      rm -f tracked-taken-state.json taken-outer-state.json
    )

    h1 DESTROY

    # Setup for the cases below, which do not yet bring up the deployment
    # themselves.
    (
      set -x
      nixops4 apply -v destroyDeployment --show-trace
      test -f destroy-doomed.json
      test -f destroy-scratch.txt
    )

    (
      set -x
      h2 "Destroy a tracked resource"
      # `doomed`'s state lands in the state resource it declared.
      nixops4 state dump destroyDeployment.state --show-trace > destroy-dump.json
      jq -e '.deployments.destroyDeployment.resources | has("doomed")' destroy-dump.json

      # `doomed` stores state itself, so the destroy has to say so.
      nixops4 resource destroy destroyDeployment.doomed --yes-destroy-state --show-trace

      [[ ! -e destroy-doomed.json ]]
      nixops4 state dump destroyDeployment.state --show-trace > destroy-dump.json
      jq -e '.deployments.destroyDeployment.resources | has("doomed") | not' destroy-dump.json

      h2 "Destroying it again names the state resource that has no state for it"
      # A tracked resource is destroyed as its state records it, so once that
      # state is gone the destroy has no account of it to work from.
      (
        set +e
        nixops4 resource destroy destroyDeployment.doomed --yes-destroy-state \
          --show-trace 2> destroy-again.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code" >&2
          exit 1
        fi
      )
      grep -F "Resource destroyDeployment.doomed has no state in destroyDeployment.state to work from." destroy-again.log
      mv destroy-again.log $out/logs/destroy-again.stderr
    )

    (
      set -x
      h2 "Destroy a resource with no declared state"
      # `scratch` has no state resource, so destroy takes it as the
      # deployment describes it.
      nixops4 resource destroy destroyDeployment.scratch --show-trace
      [[ ! -e destroy-scratch.txt ]]
    )

    (
      set -x
      # To be solved or mitigated with a read operation, where that could be supported.
      h2 "An untracked resource whose input came from an untracked one cannot be destroyed"
      # What the help text and the manual say about the untracked case: the
      # declaration is all there is, and a resource that declares no state
      # has no state for the destroy to read the output from.
      (
        set +e
        nixops4 resource destroy destroyDeployment.statelessDependent --show-trace \
          2> destroy-stateless-dependent.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code" >&2
          exit 1
        fi
      )
      cat destroy-stateless-dependent.log
      grep -F "Failed to get the inputs of destroyDeployment.statelessDependent" destroy-stateless-dependent.log
      grep -F "the current command uses the deployment in read-only mode, so output destroyDeployment.statelessSource.stdout has to come from the state" destroy-stateless-dependent.log
      grep -F "Resource destroyDeployment.statelessSource declares no state, so its outputs are not recorded" destroy-stateless-dependent.log
      mv destroy-stateless-dependent.log "$out/logs/destroy-stateless-dependent.stderr"
      test -f destroy-stateless-dependent.txt

      rm -f destroy-stateless-dependent.txt
    )

    (
      set -x
      h2 "A tracked resource is destroyed without evaluating its inputs"
      # The state contains the inputs, so a declaration that no longer
      # evaluates does not stop the destroy.
      [[ -f destroy-throwing-input.txt ]]
      echo 'throw "boom-destroy-input"' > destroy-throwing-input.nix
      nixops4 resource destroy destroyDeployment.throwingInput --show-trace
      [[ ! -e destroy-throwing-input.txt ]]
    )

    (
      set -x
      h2 "An untracked resource whose input came from a recorded one is destroyed"
      # `source` is applied and recorded, so a read-only command reads that
      # output from the state rather than applying the resource.
      test -f destroy-dependent-on-recorded.txt
      grep -F from-the-source destroy-dependent-on-recorded.txt
      nixops4 resource destroy destroyDeployment.dependentOnRecorded --show-trace
      [[ ! -e destroy-dependent-on-recorded.txt ]]
    )

    (
      set -x
      h2 "Destroy a tracked resource whose input came from another resource"
      # The state contains the inputs, so the destroy does not evaluate the
      # declaration, which a read-only command could not: `contents` takes an
      # output of `source`.
      test -f destroy-dependent.txt
      grep -F from-the-source destroy-dependent.txt
      nixops4 resource destroy destroyDeployment.source --show-trace
      nixops4 resource destroy destroyDeployment.dependent --show-trace
      [[ ! -e destroy-dependent.txt ]]
    )

    (
      set -x
      h2 "A refused destroy leaves the resource in state"
      (
        set +e
        nixops4 resource destroy destroyDeployment.stubborn --show-trace 2> destroy-refused.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code" >&2
          exit 1
        fi
      )
      grep -F "Failed to destroy resource destroyDeployment.stubborn" destroy-refused.log
      grep -F "refusing to destroy: undestroyable by construction" destroy-refused.log
      nixops4 state dump destroyDeployment.state --show-trace > destroy-dump.json
      jq -e '.deployments.destroyDeployment.resources | has("stubborn")' destroy-dump.json
      mv destroy-refused.log $out/logs/destroy-refused.stderr
    )

    (
      set -x
      h2 "Error: the root is not a resource"
      (
        set +e
        nixops4 resource destroy "" --show-trace 2> destroy-root-err.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code" >&2
          exit 1
        fi
      )
      grep -F "An empty path refers to the root, which is never a resource. Specify a non-empty path instead." destroy-root-err.log
      mv destroy-root-err.log $out/logs/destroy-root.stderr
    )

    (
      set -x
      h2 "Destroy after the declared name changed"
      # A tracked resource is destroyed as its state records it, so editing
      # the declaration in between must not redirect the destroy at the new
      # name. A resource with no state has nothing but the declaration to go
      # on, so it can only do the opposite. Both are shown here.

      [[ -f destroy-renamed-tracked-before.json ]]
      [[ -f destroy-renamed-stateless-before.txt ]]

      echo '"destroy-renamed-tracked-after.json"' > destroy-renamed-tracked-name.nix
      echo '"destroy-renamed-stateless-after.txt"' > destroy-renamed-stateless-name.nix

      # Make the newly declared names exist too, so that destroying the
      # wrong one is visible rather than silently indistinguishable.
      echo '{}' > destroy-renamed-tracked-after.json
      echo renamed > destroy-renamed-stateless-after.txt

      nixops4 resource destroy destroyDeployment.renamedTracked --yes-destroy-state \
        --show-trace
      [[ ! -e destroy-renamed-tracked-before.json ]]
      [[ -f destroy-renamed-tracked-after.json ]]

      nixops4 resource destroy destroyDeployment.renamedStateless --show-trace
      [[ -f destroy-renamed-stateless-before.txt ]]
      [[ ! -e destroy-renamed-stateless-after.txt ]]

      rm -f destroy-renamed-tracked-after.json destroy-renamed-stateless-before.txt
    )

    (
      set -x
      h2 "Destroy after the declared type changed"
      # A tracked resource is destroyed as its state records it, and the
      # provider asked is the one the declaration names now, so a type that
      # changed in between is refused rather than sent to a provider that
      # never created the resource.
      echo '"stateful_state_file"' > destroy-retyped-type.nix
      (
        set +e
        # The declaration now names a type that stores state, so the flag
        # is what gets the destroy as far as reading the state.
        nixops4 resource destroy destroyDeployment.retyped --yes-destroy-state \
          --show-trace 2> destroy-retyped.log
        [[ $? != 0 ]]
      )
      grep -F "Resource type change is not supported: memo != stateful_state_file" \
        destroy-retyped.log || { cat destroy-retyped.log; exit 1; }

      # The state stays, so a corrected declaration can still destroy the
      # resource.
      nixops4 state dump destroyDeployment.state --show-trace > destroy-dump.json
      jq -e '.deployments.destroyDeployment.resources | has("retyped")' destroy-dump.json
      mv destroy-retyped.log $out/logs/destroy-retyped.stderr
    )

    (
      set -x
      h2 "A state resource is not destroyed without the flag"
      # Everything else is destroyed from what this file records, so a
      # destroy of the deployment one resource at a time must not take it
      # out on the way.
      (
        set +e
        nixops4 resource destroy destroyDeployment.state --show-trace 2> destroy-state-left.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code" >&2
          exit 1
        fi
      )
      grep -F "Refusing to destroy destroyDeployment.state, which may contain the state of other resources and the events recorded about them, destroyed ones included. Pass --yes-destroy-state to destroy it anyway." destroy-state-left.log
      [[ -f destroy-state.json ]]
      mv destroy-state-left.log $out/logs/destroy-state-left.stderr
    )

    (
      set -x
      h2 "With the flag the provider still refuses a state that records resources"
      (
        set +e
        nixops4 resource destroy destroyDeployment.state --yes-destroy-state \
          --show-trace 2> destroy-state-refused.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code" >&2
          exit 1
        fi
      )
      grep -F "it still records resources; destroy those first" destroy-state-refused.log
      [[ -f destroy-state.json ]]
      mv destroy-state-refused.log $out/logs/destroy-state-refused.stderr
    )

    # Cleanup for the cases above.
    (
      set -x
      rm -f destroy-state.json destroy-dump.json
    )

    h1 "DESTROY: A FAILED RECORD REMOVAL IS RECOVERABLE"
    (
      set -x
      # The unwritable state file stands in for any failing state write: no
      # permission, a full disk, an unreachable store.
      nixops4 apply -v unrecordableDeployment --show-trace
      test -f unrecordable-thing.txt

      h2 "The destroy says what is left"
      chmod a-w unrecordable-state.json
      (
        set +e
        nixops4 resource destroy unrecordableDeployment.thing --show-trace \
          2> unrecordable.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code" >&2
          exit 1
        fi
      )
      [[ ! -e unrecordable-thing.txt ]]
      grep -F "Resource unrecordableDeployment.thing was destroyed, but this could not be recorded. You may run nixops4 resource destroy again to record its removal. Until the state is updated, nixops4 apply will incorrectly assume the resource is present the way it was before." unrecordable.log
      grep -F "Failed to remove resource 'unrecordableDeployment.thing' from state" unrecordable.log
      chmod u+w unrecordable-state.json
      mv unrecordable.log "$out/logs/destroy-unrecordable.stderr"
      nixops4 state dump unrecordableDeployment.state --show-trace > unrecordable-dump.json
      jq -e '.deployments.unrecordableDeployment.resources | has("thing")' unrecordable-dump.json

      h2 "An apply does not recreate the resource"
      nixops4 apply -v unrecordableDeployment --show-trace
      [[ ! -e unrecordable-thing.txt ]]

      h2 "A second destroy clears the state"
      nixops4 resource destroy unrecordableDeployment.thing --show-trace
      nixops4 state dump unrecordableDeployment.state --show-trace > unrecordable-dump.json
      jq -e '.deployments.unrecordableDeployment.resources | has("thing") | not' unrecordable-dump.json

      rm -f unrecordable-state.json unrecordable-dump.json
    )

    h1 "STATE DUMP OF A STATE RESOURCE THAT DOES NOT EXIST"
    (
      set -x
      # The dump must say that the state resource does not exist, so that an
      # empty output is not read as a deployment whose resources are gone.
      [[ ! -e state-dump-missing.json ]]
      (
        set +e
        nixops4 state dump stateDumpMissing.state --show-trace 2> state-dump-missing.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code" >&2
          exit 1
        fi
      )
      grep -F "State resource stateDumpMissing.state does not exist, so it contains no state. Apply the deployment to create it." state-dump-missing.log
      # The read must not create the file.
      [[ ! -e state-dump-missing.json ]]
      mv state-dump-missing.log $out/logs/state-dump-missing.stderr
    )

    h1 "READING A STATE RESOURCE THAT WAS NEVER APPLIED"
    (
      set -x
      # innerState is tracked by outerState, which contains no state for it until
      # it has been applied. Its declaration omits the outputs and the private
      # state it wrote, so reading from that would be a guess, and this stops
      # instead.

      # The outer state file is untracked, so a read of it where the file is
      # missing answers the empty state, which contains no state for it either.
      # The separate deployment writes it, so that innerState's state is the
      # only thing the read is missing.
      nixops4 apply -v unappliedStateSetup --show-trace
      test -f unapplied-state-outer.json

      (
        set +e
        nixops4 state dump unappliedStateDeployment.innerState --show-trace 2> unapplied-state.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code" >&2
          exit 1
        fi
      )
      cat unapplied-state.log
      grep -F "Resource unappliedStateDeployment.innerState has no state in unappliedStateDeployment.outerState to work from." unapplied-state.log

      # The error terminated `dump` before anything would be created.
      [[ ! -e unapplied-state-inner.json ]]

      mv unapplied-state.log $out/logs/unapplied-state.stderr
      rm -f unapplied-state-outer.json
    )

    h1 STATE DUMP
    (
      set -x
      echo "=== Testing state dump command ==="

      # First apply statefulDeployment so state exists
      nixops4 apply -v statefulDeployment --show-trace

      h2 "Happy path: dump state of state resource"
      nixops4 state dump statefulDeployment.state --show-trace > state-dump.json
      # Verify it's valid JSON with expected structure
      jq -e '._type == "nixopsState"' state-dump.json
      # Verify concrete resource value: initial_version memo should have value 1
      # Resources are nested under deployments.statefulDeployment because the
      # resource paths are stored relative to the root composite.
      jq -e '.deployments.statefulDeployment.resources.initial_version.input_properties.initialize_with == 1' state-dump.json

      h2 "Error: nonexistent path"
      (
        set +e
        nixops4 state dump nonExistent.path --show-trace 2> state-dump-err.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code" >&2
          exit 1
        fi
        set -e
        grep -F "Failed to dump state stored in nonExistent.path" state-dump-err.log
        grep "attribute.*nonExistent.*not found" state-dump-err.log
      )

      h2 "Error: the root is not a resource"
      (
        set +e
        nixops4 state dump "" --show-trace 2> state-dump-root-err.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code" >&2
          exit 1
        fi
      )
      grep -F "An empty path refers to the root, which is never a resource. Specify a state resource instead." state-dump-root-err.log
      mv state-dump-root-err.log $out/logs/state-dump-root.stderr

      h2 "CLI help accuracy: argument mentions state resource"
      nixops4 state dump --help > state-dump-help.txt
      grep -F "Path to a state resource" state-dump-help.txt

      h2 "Error: structural dependency blocks state dump"
      (
        set +e
        nixops4 state dump structuralResourcesAttr.child.conditionalResource --show-trace 2> state-dump-structural-err.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code" >&2
          exit 1
        fi
        set -e
        # Pin down the entire message so a refactor of the Err variant of
        # MembersListed/MemberLoaded surfaces here as well as at the type site.
        grep -Fx "nixops4 error: Cannot load 'structuralResourcesAttr.child.conditionalResource': blocked by structural dependency (depends on structuralResourcesAttr.selector.value)" state-dump-structural-err.log
      )

      mv state-dump-structural-err.log $out/logs/state-dump-structural-dependency.stderr

      h2 "Error: path resolves to composite, not resource"
      (
        set +e
        nixops4 state dump statefulDeployment --show-trace 2> state-dump-composite-err.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code" >&2
          exit 1
        fi
        set -e
        grep -F "'statefulDeployment' is a composite, not an individual resource. Specify a state resource inside it; \`nixops4 members list statefulDeployment\` shows its members." state-dump-composite-err.log
      )

      mv state-dump-composite-err.log $out/logs/state-dump-composite-not-resource.stderr

      h2 "Error: non-state resource"
      (
        set +e
        nixops4 state dump statefulDeployment.initial_version --show-trace 2> state-dump-non-state-err.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code" >&2
          exit 1
        fi
        set -e
        grep -F "could not be read as a state resource" state-dump-non-state-err.log
        grep -F "Resource statefulDeployment.initial_version is of type 'memo', which does not store state. Use a resource of a type documented with \"Stores State: Yes\", which a resource type declares by setting \`providesState = true\`." state-dump-non-state-err.log
      )

      h2 "Error: state dump when stateless dependency not created"
      (
        set +e
        nixops4 state dump stateDumpDepStateless.state --show-trace 2> state-dump-dep-stateless-err.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code" >&2
          exit 1
        fi
        set -e
        grep -F "the current command uses the deployment in read-only mode, so output stateDumpDepStateless.upstream.stdout has to come from the state" state-dump-dep-stateless-err.log
        grep -F "Resource stateDumpDepStateless.upstream declares no state, so its outputs are not recorded" state-dump-dep-stateless-err.log
        grep -F "stateDumpDepStateless.upstream.stdout" state-dump-dep-stateless-err.log
      )

      mv state-dump-dep-stateless-err.log $out/logs/state-dump-dep-stateless.stderr

      h2 "Error: state dump when stateful dependency not created"
      (
        set +e
        nixops4 state dump stateDumpDepStateful.state --show-trace 2> state-dump-dep-stateful-err.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code" >&2
          exit 1
        fi
        set -e
        grep -F "the current command uses the deployment in read-only mode, so output stateDumpDepStateful.upstream.value has to come from the state" state-dump-dep-stateful-err.log
        # The state resource contains no state yet, so it contains nothing for
        # `upstream` either.
        grep -F "Resource stateDumpDepStateful.upstream has no state in stateDumpDepStateful.upstreamState to work from" state-dump-dep-stateful-err.log
        grep -F "stateDumpDepStateful.upstream.value" state-dump-dep-stateful-err.log
      )

      mv state-dump-dep-stateful-err.log $out/logs/state-dump-dep-stateful.stderr

      h2 "State dump of a tracked state file whose file is gone"
      # `innerState` is tracked by `outerState`, so its state says it was
      # created. NixOps reads that state, so it takes no state from the
      # provider as a loss rather than as a state to create.
      nixops4 apply -v trackedStateFile --show-trace
      [[ -f tracked-outer-state.json ]]
      [[ -f tracked-inner-state.json ]]
      rm tracked-inner-state.json
      (
        set +e
        nixops4 state dump trackedStateFile.innerState --show-trace > tracked-gone.json 2> tracked-gone-err.log
        exit_code=$?
        if [ "$exit_code" -eq 0 ]; then
          echo "FAIL: expected nonzero exit code, got the state instead:" >&2
          cat tracked-gone.json >&2
          exit 1
        fi
        set -e
        grep -F "'trackedStateFile.innerState' could not be read as a state resource" tracked-gone-err.log
        grep -F "State resource trackedStateFile.innerState was created, according to the state that tracks it, but its provider reports that it does not exist. The state it contained may have been lost." tracked-gone-err.log
      )

      mv tracked-gone-err.log $out/logs/state-dump-tracked-state-file-gone.stderr

      # The same loss stops an apply and a destroy, which print the message
      # on its own: `state dump` is the one command that names the resource
      # above it as well.
      for command in "apply -v trackedStateFile" "resource destroy trackedStateFile.thing"; do
        (
          set +e
          # shellcheck disable=SC2086
          nixops4 $command --show-trace 2> tracked-gone-err.log
          exit_code=$?
          if [ "$exit_code" -eq 0 ]; then
            echo "FAIL: expected nonzero exit code from $command" >&2
            exit 1
          fi
          set -e
          grep -F "State resource trackedStateFile.innerState was created, according to the state that tracks it" tracked-gone-err.log
        )
      done
      [[ ! -e tracked-inner-state.json ]]

      mv tracked-gone-err.log $out/logs/state-loss-destroy.stderr
      rm -f tracked-gone.json tracked-outer-state.json

      h2 "State dump of a resource named by a recorded output"
      # Once `upstream` is applied, its output is in `upstreamState`, so the
      # dump reads it from there rather than refusing to apply anything.
      nixops4 apply -v stateDumpDepStateful --show-trace
      nixops4 state dump stateDumpDepStateful.state --show-trace > state-dump-dep-stateful.json
      # The file the recorded output names is this deployment's own state,
      # which records `leaf`. `upstream-state.json`, the other state file
      # here, records `upstream`, so what each one records tells them apart.
      jq -e '.deployments.stateDumpDepStateful.resources.leaf.input_properties.initialize_with == "leaf-of-stateful"' state-dump-dep-stateful.json
      jq -e '.deployments.stateDumpDepStateful.resources | has("upstream") | not' state-dump-dep-stateful.json
      rm -f state-dump-dep-stateful.json state-name-from-stateful.json upstream-state.json

      # Clean up
      mv state-dump-err.log $out/logs/state-dump-nonexistent.stderr
      mv state-dump-non-state-err.log $out/logs/state-dump-non-state-resource.stderr
      rm -f state-dump.json state-dump-help.txt nixops4-state.json
    )

    h1 SUCCESS
    touch $out
  ''
