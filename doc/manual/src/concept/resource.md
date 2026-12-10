# Resource

A NixOps _resource_ is a unit of configuration that represents a certain real world entity, such as a virtual machine, a DNS record, or a NixOS installation.

Resources are the building blocks of a NixOps deployment.
They have _inputs_ and _outputs_ that can be connected to each other by passing Nix values around, so if resources are the bricks, Nix expressions are the mortar.
Both inputs and outputs are represented as Nix attributes. When you write a deployment expression, you create inputs by creating these attributes.
These attribute may in turn use other resources' outputs as their values.
An output is accessed by referring to the resource's attribute in the deployment expression.
An input may depend on zero or more outputs, but the references between resources must not form a cycle.

NixOps manages this data flow for you.

A [_resource provider_](../resource-provider/index.md) implements the operations that create, update, and delete the real world entity that the resource represents.

## State Management

Some resources need to maintain state between deployments. For example, a resource that generates a unique ID or stores configuration that should persist across updates. Resource types can declare whether they require state management through the `requireState` field.

Where a provider creates a new identity for the entity, such as a cloud instance id, it must often remember that identity in order to update, read or destroy the entity, which makes the resource stateful.
A resource whose identity is in its inputs can work without state, albeit less controlled. For instance, the `file` resource only supports renames when its state is tracked.

When a resource type has `requireState = true`:
- The resource must specify a `state` handler (typically a reference to another resource that manages the state storage)
- NixOps will validate that the state handler is properly configured
- The resource provider can store and retrieve persistent state through this handler

When a resource type has `requireState = false`:
- The resource does not need a state handler
- The resource is stateless and can be idempotently recreated from its inputs

### Changing a Declaration

What NixOps can do depends on whether the resource state is tracked or not, i.e. whether [`state`](../state/index.md) is set.

When a resource is tracked, NixOps knows the state as it was last applied.
This means it can hand the provider both this previous state and the declared intended state,
so that the provider can carry out the changes with full information.
Destroying follows the same idea: it removes what was created rather than whatever the declaration names now.

Otherwise, the prior state of the resource is unknown to NixOps.
This means that the provider must always perform an "upsert"-style operation: create if it doesn't exist yet, and update if it does.
Often this is good enough, but it breaks down when the resource has a mutable identity.
For instance, the `name` property of a file resource may have changed, but without tracking the previous state, the provider can not know to rename it.
Instead, you will have a new resource under the new name, and the old resource remains, without a way for NixOps to remove it or tell you that it's still there.
This can be a costly affair, so virtually all cloud provisioning resources require state and can not be used without it (even if in some cases they could work statelessly).
NixOps does not delete a resource when its declaration is removed<!-- planned -->, so run `nixops4 resource destroy` on it before you remove the declaration.
For an untracked resource, the declaration is the only description of what to delete.
Destroying a resource that stores the state of other resources fails unless `--yes-destroy-state` is passed. `state_file` refuses as long as it records a live resource.

So if you use stateless deployments, make sure the names you use are unchanging, or if they do change, you manage the change yourself.

### Provider-Private State

Private state lets providers remember information without exposing it to deployment expressions, as a matter of encapsulation and to keep the expressions from being affected by unexpected changes, whether that's by accident or intentional.
Furthermore, some information is simply irrelevant to users, so we do not want to have it appear in the user-facing documentation either.

So instead of remembering such information through outputs, a provider returns private values as part of the `privateState` field of its create and update responses.
Then NixOps stores `privateState` alongside the resource in the deployment state and hands it back verbatim with the resource on every later operation.
Each create or update response replaces the stored value, so a provider that keeps private state returns it in every response, and a response carrying `null` clears it.

The shape and meaning of the value are entirely up to the provider; NixOps treats it as opaque JSON.

Private state functionality depends on having a deployment state to keep it in.
A resource created with `isStateful = false;` may not have it, so a `privateState` other than `null` in its create response is discarded, with a warning.
A provider that needs private state must declare `requireState = true` and should refuse a create operation that does not indicate it is stateful, as described under [Private State](../resource-provider/interface.md#private-state).

Private means private to the provider, not secret: the value is kept in the deployment state, where it is no better protected than the rest of that state, so it is not a place for credentials.

### Skipping Unchanged Resources

When NixOps applies a stateful resource whose inputs haven't changed since the last apply, it considers the resource up to date and does not perform the update operation.
This keeps deployments fast by only invoking providers when inputs actually change.

This relies on two assumptions:

1. **No out-of-band changes**: the resource has not been modified outside of NixOps.
   Drift detection and reconciliation [will be](https://github.com/nixops4/nixops4/issues/161) NixOps responsibilities, but they are not part of the normal `apply` flow, because that would unnecessarily slow down deployments.
   If your deployment needs drift detection, it should run continuously rather than on update, so that problems are detected promptly.
2. **No significant side effects**: the update operation does not perform essential work beyond bringing the resource to its desired state.
   Concerns such as lease renewal are outside the scope of resource providers and should be handled by services or scheduled tasks instead.

### Read-only resolution

Some commands' purpose is not to make changes, but they do evaluate part of your deployment, which may need values from resources.
`nixops4 resource destroy` resolves this way too, although it does make a change.

Such a command never applies a resource to get those values.
It takes them from the state, so the resource that produced them has to be tracked and applied beforehand.
An untracked resource records no outputs, so there the command stops.<!-- TODO: mitigate with Read operation -->

Where such a value decides which members a composite has, the path cannot be resolved at all<!-- planned -->.

## Resource Dependencies

Resources can depend on each other in two different ways:

### Output → Input Dependencies

Most dependencies between resources involve one resource's output becomes another resource's input.
The resource graph topology is static:

```nix
{ members, ... }:
{
  members.database = {
    type = "postgresql_database";
    inputs.name = "myapp";
  };

  members.user = {
    type = "postgresql_user";
    inputs.database = members.database.outputs.name;
  };
}
```

### Structural Dependencies

The component graph topology itself depends on resource outputs. Sub-component attributes are computed dynamically.

```nix
{ lib, members, ... }:
{
  members.settings = {
    imports = [ ./settings-resource.nix ];
    inputs.location = "https://panel.example.com/config.json";
  };

  members.clients.members =
    # Structural dependency: the members structure under clients depends on the outputs of the settings resource
    lib.mapAttrs
      (clientName: clientConfig: {
        imports = [ ./client.nix ];
        clientConfig = clientConfig;
      })
      members.settings.outputs.clients;

  members.shared.members = {
    # Static members here would not be structural dependencies
  }
  # This conditional member is also a structural dependency on the settings resource
  // lib.optionalAttrs members.settings.outputs.logging.enable {
    log_token = {
      # ...
    };
  };
}
```

Structural dependencies can only refer to `members` attrsets that can be evaluated independently of the affected structure.
Specifically:
- A structural dependency in `members` cannot refer to any of the members contained within that member set.
- It *is* possible to refer to sibling or parent members, assuming no mutual structural dependencies.
