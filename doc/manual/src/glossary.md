# Glossary

What NixOps4 means by the terms it uses.

<!--
This document doubles as somewhat of a writing guide.

Examples or test fixtures may occasionally use a related word, as long as
it doesn't replace a term from here.
For example, an example or test may use the term "deployment" to represent
the activity for which `nixops4 apply` is typically used, or for referring
to parts of the configuration that are routinely applied individually, but
calling a *composite* a deployment is not ok.

You'll find notes in comments, such as `Avoid synonym:` and `Contrast:`, which
are not that useful to readers; those are for us raw markdown writing guide
readers.
-->

## Declaration, state, entity

Each row is one aspect of a [resource].

| | [declaration] | [state] | entity |
|---|---|---|---|
| existence | declared, undeclared | recorded, unrecorded | exists, gone |
| identifier | the member path | the member path | some projection of private state and outputs |
| inputs | the declared inputs | the inputs at its creation or last update | a request of sorts |
| outputs | in argument position | the outputs as last returned | a response of sorts |
| structure | expression, from tree of either composite or resource | JSON, from tree of both composite and resource simultaneously | provider-mediated |

## Structure

Component
: A [resource] or a [composite]. Addressed by a path.

Member
: A [component] in relation to the [composite] that contains it.
  In member path `foo.bar`, `bar` is a member of `foo`.
  The [root] is not a member.
  Members are addressed by non-empty paths.

Composite
: A [component] that has [members][member].
  <!-- Avoid synonym: deployment. The manual uses deployment for the activity
  only, and only where `apply` is too specific. -->

Root
: The [component] that [`nixops4.lib.mkRoot`] produces.
  NixOps4 requires it to be a [composite].
  See [Root Expression].

Resource
: A [component] that represents a real world entity, managed with a [provider].
  See [the Resource chapter][Resource concept].

Declaration
: Any value or sub-value returned by the user's Nix expression for the purpose of specifying what NixOps4 should create, manage, etc.
  <!-- Avoid synonym: config, spec, definition. -->
  <!-- This overlaps the module system's declaration/definition pair; usually not a problem. -->

Provider
: The program that implements the operations of the [resource protocol] for one or
  more resource types.
  See [Resource Provider].

## State and tracking

State
: What a [state resource] stores about [resources][resource], as it stands.
  The part of it that belongs to one resource is "the state of that resource".
  See [the State chapter][State chapter].
  <!-- Avoid synonym: record (noun), entry, snapshot, projection (of an event log). -->
  <!-- Contrast: declaration, event log. -->

State event
: One change to the [state], e.g. as a [JSON Patch].

Event log
: The sequence of [state events][state event] that a [state resource] keeps, assuming it keeps one.
  [`state_file`] does.

Record
: To write into the [state].
  <!-- The verb only. -->

State resource
: A [resource] whose [provider] implements the [state operations] of the resource
  protocol for its type, so other resources can store their [state] in it. Its
  declaration has `providesState = true;`.
  <!-- Avoid synonym: state provider resource, state-providing resource. -->

Tracked
: A [resource] is tracked when its [declaration] references a `state` resource, and
  untracked when it does not. An untracked resource is described by its
  declaration alone.
  <!-- Contrast: required -> stateful, at runtime -> recorded -->

Stateful
: A [resource] is stateful when it requires [state] to work. Its declaration says so
  with [`requireState`], and refers to a [state resource], so the resource is [tracked].

Private state
: Provider-owned opaque JSON. NixOps4 stores it with the [state] of the
  [resource] and hands it back on the next operation, and Nix expressions never see
  it.
  See [Private State][Private State protocol] in the resource protocol.
  <!-- Contrast: public -> tracked outputs -->

[component]: #component
[member]: #member
[composite]: #composite
[root]: #root
[resource]: #resource
[declaration]: #declaration
[provider]: #provider
[state]: #state
[state event]: #state-event
[state resource]: #state-resource
[tracked]: #tracked

[`nixops4.lib.mkRoot`]: ./lib/index.md#mkRoot
[Root Expression]: ./root-expression.md
[Resource concept]: ./concept/resource.md
[Resource Provider]: ./resource-provider/index.md
[resource protocol]: ./resource-provider/interface.md#protocol
[state operations]: ./resource-provider/interface.md#state-operations
[`requireState`]: ./resource-provider/index.md#state-requirements
[Private State protocol]: ./resource-provider/interface.md#private-state
[State chapter]: ./state/index.md
[`state_file`]: ./providers/local/state_file.md
[JSON Patch]: https://www.rfc-editor.org/rfc/rfc6902
