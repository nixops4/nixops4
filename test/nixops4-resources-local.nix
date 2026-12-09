# Run:
#   nix build .#checks.<system>.nixops4-resources-local
{
  hello,
  jq,
  nixops4-resource-runner,
  nixops4-resources-local,
  runCommand,
  jsonschema,
  die,
}:

runCommand "check-nixops4-resources-local"
  {
    nativeBuildInputs = [
      nixops4-resource-runner
      nixops4-resources-local
      jq
      hello
      die
      jsonschema
    ];
  }
  ''
    # Test "file" resource

    nixops4-resource-runner create \
      --provider-exe nixops4-resources-local \
      --type file \
      --input-str name test.txt \
      --input-str contents hi \
      > out.json
    cat out.json

    # check that no output properties were returned
    (set -x; jq -e '. == { "outputProperties": { }, "privateState": null }' out.json)

    echo -n hi > expected
    (set -x; diff expected test.txt)

    # A tracked file is renamed when its declared name changes, which is
    # possible because the previous inputs say which file it was. The contents
    # change in the same update, as they may in practice.

    nixops4-resource-runner create \
      --provider-exe nixops4-resources-local \
      --type file \
      --stateful \
      --input-str name rename-src.txt \
      --input-str contents hi \
      > file_rename_create.json

    # A mode that a newly written file cannot have, so that the destination
    # can be told apart from one written from scratch.
    chmod 700 rename-src.txt

    nixops4-resource-runner update \
      --provider-exe nixops4-resources-local \
      --type file \
      --inputs-json '{"name": "rename-dst.txt", "contents": "renamed"}' \
      --previous-inputs-json '{"name": "rename-src.txt", "contents": "hi"}' \
      --previous-outputs-json '{}' \
      > file_rename.json
    cat file_rename.json

    (set -x; jq -e '. == { "outputProperties": { }, "privateState": null }' file_rename.json)
    echo -n renamed > expected_renamed
    (set -x; diff expected_renamed rename-dst.txt)
    [[ ! -e rename-src.txt ]]
    [[ "700" == "$(stat -c %a rename-dst.txt)" ]]

    # Test "exec" resource

    nixops4-resource-runner create \
      --provider-exe nixops4-resources-local \
      --type exec \
      --input-str executable 'hello' \
      --input-json args '["--greeting", "hi there"]' \
      > out.json
    cat out.json

    (set -x; jq -e '. == { "outputProperties": { "stdout": "hi there\n" }, "privateState": null }' out.json)

    # Exit code

    (
      set +e
      nixops4-resource-runner create \
        --provider-exe nixops4-resources-local \
        --type exec \
        --input-str executable 'die' \
        --input-json args '["oh no, this and that failed"]' \
        > out.json 2> exec_exit_err.log
      [[ $? == 1 ]]
    )
    [[ ! -s out.json ]]
    grep -F "oh no, this and that failed" exec_exit_err.log

    # Test "memo" resource - create with state persistence

    nixops4-resource-runner create \
      --provider-exe nixops4-resources-local \
      --type memo \
      --stateful \
      --input-json initialize_with '"hello world"' \
      > memo_create.json
    cat memo_create.json

    (set -x; jq -e '. == { "outputProperties": { "value": "hello world" }, "privateState": null }' memo_create.json)

    # Test "memo" resource - update (should preserve original value)

    nixops4-resource-runner update \
      --provider-exe nixops4-resources-local \
      --type memo \
      --inputs-json '{"initialize_with": "new value"}' \
      --previous-inputs-json '{"initialize_with": "hello world"}' \
      --previous-outputs-json '{"value": "hello world"}' \
      > memo_update.json
    cat memo_update.json

    (set -x; jq -e '. == { "outputProperties": { "value": "hello world" }, "privateState": null }' memo_update.json)

    # Test "exec" resource - update re-executes with new args

    nixops4-resource-runner update \
      --provider-exe nixops4-resources-local \
      --type exec \
      --inputs-json '{"executable": "hello", "args": ["--greeting", "updated greeting"], "once": false}' \
      --previous-inputs-json '{"executable": "hello", "args": ["--greeting", "old greeting"], "once": false}' \
      --previous-outputs-json '{"stdout": "old greeting\n"}' \
      > exec_update.json
    cat exec_update.json

    (set -x; jq -e '. == { "outputProperties": { "stdout": "updated greeting\n" }, "privateState": null }' exec_update.json)

    # Test "exec" resource - once=true create (stateful, executes normally)

    nixops4-resource-runner create \
      --provider-exe nixops4-resources-local \
      --type exec \
      --stateful \
      --input-str executable 'hello' \
      --input-json args '["--greeting", "once greeting"]' \
      --input-json once 'true' \
      > exec_once_create.json
    cat exec_once_create.json

    (set -x; jq -e '. == { "outputProperties": { "stdout": "once greeting\n" }, "privateState": null }' exec_once_create.json)

    # Test "exec" resource - once=true update (preserves original output)

    nixops4-resource-runner update \
      --provider-exe nixops4-resources-local \
      --type exec \
      --inputs-json '{"executable": "hello", "args": ["--greeting", "new args"], "once": true}' \
      --previous-inputs-json '{"executable": "hello", "args": ["--greeting", "once greeting"], "once": true}' \
      --previous-outputs-json '{"stdout": "once greeting\n"}' \
      > exec_once_update.json
    cat exec_once_update.json

    (set -x; jq -e '. == { "outputProperties": { "stdout": "once greeting\n" }, "privateState": null }' exec_once_update.json)

    # Test "exec" resource - once=true WITHOUT stateful must fail

    (
      set +e
      nixops4-resource-runner create \
        --provider-exe nixops4-resources-local \
        --type exec \
        --input-str executable 'hello' \
        --input-json args '[]' \
        --input-json once 'true' \
        > exec_once_stateless_out.json 2> exec_once_stateless_err.log
      [[ $? == 1 ]]
    )
    # stdout should be empty (no JSON output on error)
    [[ ! -s exec_once_stateless_out.json ]]
    # stderr should contain the specific error
    grep -F "exec resource with once=true requires state (use isStateful)" exec_once_stateless_err.log

    # An update that keeps the name writes the file where it is

    echo -n old > inplace.txt
    nixops4-resource-runner update \
      --provider-exe nixops4-resources-local \
      --type file \
      --inputs-json '{"name": "inplace.txt", "contents": "new"}' \
      --previous-inputs-json '{"name": "inplace.txt", "contents": "old"}' \
      --previous-outputs-json '{}' \
      > file_inplace.json
    cat file_inplace.json

    (set -x; jq -e '. == { "outputProperties": { }, "privateState": null }' file_inplace.json)
    echo -n new > expected_new
    (set -x; diff expected_new inplace.txt)

    # Test that memo resource bails when created statelessly

    (
      set +e
      nixops4-resource-runner create \
        --provider-exe nixops4-resources-local \
        --type memo \
        --input-json initialize_with '"test value"' \
        > memo_stateless_out.json 2> memo_stateless_err.log
      [[ $? == 1 ]]
    )
    [[ ! -s memo_stateless_out.json ]]
    grep -F "memo resources require state (isStateful must be true)" memo_stateless_err.log

    # Test "file" resource - a tracked create whose write fails removes the
    # empty file it made, so that a retry does not find the path taken.
    # A file size limit of zero makes the write fail. Without the trap, the
    # signal kills the provider instead, and the create reports that.

    # The limit applies to the subshell and what it starts, so the log is
    # written through a pipe by a process outside it.
    (
      trap "" XFSZ
      ulimit -f 0
      set +e
      nixops4-resource-runner create \
        --provider-exe nixops4-resources-local \
        --type file \
        --stateful \
        --input-str name limited.txt \
        --input-str contents hi
      echo "rc=$?"
    ) 2>&1 | tee file_limited.log
    grep -F "Could not write limited.txt" file_limited.log
    grep -F "File too large (os error 27)" file_limited.log
    grep -Fx "rc=1" file_limited.log
    [[ ! -e limited.txt ]]

    # Test "state_file" resource - create new state file

    nixops4-resource-runner create \
      --provider-exe nixops4-resources-local \
      --type state_file \
      --input-str name "test-state.json" \
      > state_create.json
    cat state_create.json

    (set -x; jq -e '. == { "outputProperties": { }, "privateState": null }' state_create.json)

    # Verify the state file was created with initial state

    [[ -f "test-state.json" ]]
    echo "Initial state file contents:"
    cat test-state.json

    # Test state_read - should return empty initial state

    nixops4-resource-runner state-read \
      --provider-exe nixops4-resources-local \
      --type state_file \
      --inputs-json '{"name": "test-state.json"}' \
      --outputs-json '{}' \
      > state_read_initial.json
    cat state_read_initial.json

    (set -x; jq -e '._type == "nixopsState"' state_read_initial.json)
    (set -x; jq -e '.resources == {}' state_read_initial.json)
    (set -x; jq -e '.deployments == {}' state_read_initial.json)

    # Test state_event - add a resource to the state

    nixops4-resource-runner state-event \
      --provider-exe nixops4-resources-local \
      --type state_file \
      --inputs-json '{"name": "test-state.json"}' \
      --outputs-json '{}' \
      --event "create" \
      --nixops-version "4.0.0-test" \
      --patch-json '[
        {
          "op": "add",
          "path": "/resources/myfile",
          "value": {
            "type": "file",
            "input_properties": {"name": "test.txt", "contents": "hello"},
            "output_properties": {"inode": 123}
          }
        }
      ]'

    # Test state_read after adding resource

    nixops4-resource-runner state-read \
      --provider-exe nixops4-resources-local \
      --type state_file \
      --inputs-json '{"name": "test-state.json"}' \
      --outputs-json '{}' \
      > state_read_after_add.json
    cat state_read_after_add.json

    (set -x; jq -e '.resources.myfile.type == "file"' state_read_after_add.json)
    (set -x; jq -e '.resources.myfile.input_properties.name == "test.txt"' state_read_after_add.json)
    (set -x; jq -e '.resources.myfile.input_properties.contents == "hello"' state_read_after_add.json)
    (set -x; jq -e '.resources.myfile.output_properties == {"inode": 123}' state_read_after_add.json)

    # Test state_event - modify the resource

    nixops4-resource-runner state-event \
      --provider-exe nixops4-resources-local \
      --type state_file \
      --inputs-json '{"name": "test-state.json"}' \
      --outputs-json '{}' \
      --event "update" \
      --nixops-version "4.0.0-test" \
      --patch-json '[
        {
          "op": "replace",
          "path": "/resources/myfile/input_properties/contents",
          "value": "modified content"
        }
      ]'

    # Test state_read after modification

    nixops4-resource-runner state-read \
      --provider-exe nixops4-resources-local \
      --type state_file \
      --inputs-json '{"name": "test-state.json"}' \
      --outputs-json '{}' \
      > state_read_after_modify.json
    cat state_read_after_modify.json

    (set -x; jq -e '.resources.myfile.input_properties.contents == "modified content"' state_read_after_modify.json)
    (set -x; jq -e '.resources.myfile.output_properties == {"inode": 123}' state_read_after_add.json)

    # Test state_event - remove the resource

    nixops4-resource-runner state-event \
      --provider-exe nixops4-resources-local \
      --type state_file \
      --inputs-json '{"name": "test-state.json"}' \
      --outputs-json '{}' \
      --event "destroy" \
      --nixops-version "4.0.0-test" \
      --patch-json '[
        {
          "op": "remove",
          "path": "/resources/myfile"
        }
      ]'

    # Test state_read after removal

    nixops4-resource-runner state-read \
      --provider-exe nixops4-resources-local \
      --type state_file \
      --inputs-json '{"name": "test-state.json"}' \
      --outputs-json '{}' \
      > state_read_after_remove.json
    cat state_read_after_remove.json

    (set -x; jq -e '.resources == {}' state_read_after_remove.json)

    # Test state_file with existing file - should not modify existing content

    # Make a backup of the existing state file
    cp test-state.json test-state-backup.json

    nixops4-resource-runner create \
      --provider-exe nixops4-resources-local \
      --type state_file \
      --input-str name "test-state.json" \
      > state_create_existing.json
    cat state_create_existing.json

    (set -x; jq -e '. == { "outputProperties": { }, "privateState": null }' state_create_existing.json)

    # Verify the existing file was not modified
    (set -x; diff test-state.json test-state-backup.json)

    # Test creating state_file with non-existent file should create it

    nixops4-resource-runner create \
      --provider-exe nixops4-resources-local \
      --type state_file \
      --input-str name "new-state.json" \
      > state_create_new.json
    cat state_create_new.json

    [[ -f "new-state.json" ]]

    # Test "state_file" resource - update moves the file to the new name

    nixops4-resource-runner create \
      --provider-exe nixops4-resources-local \
      --type state_file \
      --input-str name "move-state.json" \
      > state_create_to_move.json

    nixops4-resource-runner update \
      --provider-exe nixops4-resources-local \
      --type state_file \
      --inputs-json '{"name": "moved-state.json"}' \
      --previous-inputs-json '{"name": "move-state.json"}' \
      --previous-outputs-json '{}' \
      > state_update_move.json
    cat state_update_move.json

    (set -x; jq -e '. == { "outputProperties": { }, "privateState": null }' state_update_move.json)
    [[ ! -e "move-state.json" ]]
    [[ -f "moved-state.json" ]]

    # Test "state_file" resource - update onto a taken name is refused

    echo "someone else" > taken-state.json
    (
      set +e
      nixops4-resource-runner update \
        --provider-exe nixops4-resources-local \
        --type state_file \
        --inputs-json '{"name": "taken-state.json"}' \
        --previous-inputs-json '{"name": "moved-state.json"}' \
        --previous-outputs-json '{}' \
        > state_update_taken.json 2> state_update_taken_err.log
      [[ $? == 1 ]]
    )
    cat state_update_taken_err.log
    grep -F "Could not move moved-state.json to taken-state.json, because taken-state.json already exists" state_update_taken_err.log
    [[ -f "moved-state.json" ]]
    (set -x; grep -F "someone else" taken-state.json)

    # Test "state_file" resource - update of a file that is not there

    (
      set +e
      nixops4-resource-runner update \
        --provider-exe nixops4-resources-local \
        --type state_file \
        --inputs-json '{"name": "gone-state-new.json"}' \
        --previous-inputs-json '{"name": "gone-state.json"}' \
        --previous-outputs-json '{}' \
        > state_update_gone.json 2> state_update_gone_err.log
      [[ $? == 1 ]]
    )
    cat state_update_gone_err.log
    grep -F "Could not move gone-state.json to gone-state-new.json: gone-state.json does not exist" state_update_gone_err.log
    [[ ! -e "gone-state-new.json" ]]

    # Test invalid state file handling

    echo "invalid json" > invalid-state.json
    (
      set +e
      nixops4-resource-runner create \
        --provider-exe nixops4-resources-local \
        --type state_file \
        --input-str name "invalid-state.json" \
        > state_invalid_out.json 2> state_invalid_err.log
      [[ $? == 1 ]]
    )
    [[ ! -s state_invalid_out.json ]]
    grep -F "State file invalid" state_invalid_err.log

    # Test reading a state file that does not exist: the answer is no state,
    # and the read does not create the file.

    nixops4-resource-runner state-read \
      --provider-exe nixops4-resources-local \
      --type state_file \
      --inputs-json '{"name": "absent-state.json"}' \
      --outputs-json '{}' \
      > state_absent_out.json
    # No state at all, which is not the same answer as an empty state. What
    # that means for the deployment is for NixOps to say, which knows whether
    # this state resource has a record of its own.
    (set -x; jq -e '. == null' state_absent_out.json)
    [[ ! -e "absent-state.json" ]]

    # Test "file" destroy - removes the file, and an absent file is success

    [[ -f test.txt ]]
    nixops4-resource-runner destroy \
      --provider-exe nixops4-resources-local \
      --type file \
      --inputs-json '{"name": "test.txt", "contents": "hi"}' \
      --outputs-json '{}'
    [[ ! -e test.txt ]]

    nixops4-resource-runner destroy \
      --provider-exe nixops4-resources-local \
      --type file \
      --inputs-json '{"name": "test.txt", "contents": "hi"}' \
      --outputs-json '{}'

    # Test "state_file" destroy - refused while it still records resources

    nixops4-resource-runner state-event \
      --provider-exe nixops4-resources-local \
      --type state_file \
      --inputs-json '{"name": "new-state.json"}' \
      --outputs-json '{}' \
      --event "create" \
      --nixops-version "4.0.0-test" \
      --patch-json '[
        {
          "op": "add",
          "path": "/resources/blocker",
          "value": {
            "type": "file",
            "input_properties": {"name": "blocker.txt", "contents": "x"},
            "output_properties": {}
          }
        }
      ]'

    (
      set +e
      nixops4-resource-runner destroy \
        --provider-exe nixops4-resources-local \
        --type state_file \
        --inputs-json '{"name": "new-state.json"}' \
        --outputs-json '{}' \
        > state_destroy_out.json 2> state_destroy_err.log
      [[ $? == 1 ]]
    )
    grep -F "Refusing to destroy state file new-state.json: it still records resources; destroy those first" \
      state_destroy_err.log
    [[ -f new-state.json ]]

    # ... and succeeds once it records none

    nixops4-resource-runner state-event \
      --provider-exe nixops4-resources-local \
      --type state_file \
      --inputs-json '{"name": "new-state.json"}' \
      --outputs-json '{}' \
      --event "destroy" \
      --nixops-version "4.0.0-test" \
      --patch-json '[
        {
          "op": "remove",
          "path": "/resources/blocker"
        }
      ]'

    nixops4-resource-runner destroy \
      --provider-exe nixops4-resources-local \
      --type state_file \
      --inputs-json '{"name": "new-state.json"}' \
      --outputs-json '{}'
    [[ ! -e new-state.json ]]

    # A state document whose shape it cannot read is refused as well, so that
    # a resource the file may record is not orphaned by deleting it.
    nixops4-resource-runner create \
      --provider-exe nixops4-resources-local \
      --type state_file \
      --inputs-json '{"name": "malformed-state.json"}'

    nixops4-resource-runner state-event \
      --provider-exe nixops4-resources-local \
      --type state_file \
      --inputs-json '{"name": "malformed-state.json"}' \
      --outputs-json '{}' \
      --event "update" \
      --nixops-version "4.0.0-test" \
      --patch-json '[
        {
          "op": "replace",
          "path": "",
          "value": []
        }
      ]'

    (
      set +e
      nixops4-resource-runner destroy \
        --provider-exe nixops4-resources-local \
        --type state_file \
        --inputs-json '{"name": "malformed-state.json"}' \
        --outputs-json '{}' \
        2> malformed_destroy_err.log
      [[ $? == 1 ]]
    )
    grep -F "Refusing to destroy state file malformed-state.json: cannot tell whether it still records resources" malformed_destroy_err.log
    grep -F "its state is not an object" malformed_destroy_err.log
    [[ -f malformed-state.json ]]

    # Test reading a state file whose directory does not exist: the read
    # reports it, rather than leaving it for the create.

    (
      set +e
      nixops4-resource-runner state-read \
        --provider-exe nixops4-resources-local \
        --type state_file \
        --inputs-json '{"name": "nodir/absent-state.json"}' \
        --outputs-json '{}' \
        > state_nodir_out.json 2> state_nodir_err.log
      [[ $? == 1 ]]
      set -e
      [[ ! -s state_nodir_out.json ]]
      grep -F "Could not read state file nodir/absent-state.json, because the directory nodir does not exist" state_nodir_err.log
    )

    echo "All state persistence tests passed!"

    # Test documentation examples - verify state-read resolves correctly

    echo "Testing documentation examples state resolution..."

    # Copy the documentation state file example
    cp ${../doc/manual/src/state/snippets/state-file.json} doc-state-file.json

    # Read the state using our state_file resource
    nixops4-resource-runner state-read \
      --provider-exe nixops4-resources-local \
      --type state_file \
      --inputs-json '{"name": "doc-state-file.json"}' \
      --outputs-json '{}' \
      > doc-state-read-result.json

    # Compare with the expected resolved state from documentation
    echo "Expected resolved state:"
    cat ${../doc/manual/src/state/snippets/resolved-state.json}
    echo "Actual state-read result:"
    cat doc-state-read-result.json

    # Check if they match
    jq -e '. == input' doc-state-read-result.json ${../doc/manual/src/state/snippets/resolved-state.json}

    echo "Documentation examples state resolution test passed!"

    touch $out
  ''
