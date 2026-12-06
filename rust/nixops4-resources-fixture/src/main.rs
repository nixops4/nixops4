//! Test-only resource provider for NixOps4.
//!
//! Each resource type here exists to exercise one facet of the
//! NixOps4 resource protocol or NixOps4 coordinating behavior.

use anyhow::{bail, Context, Result};
use nixops4_resource::framework::{run_main, ResourceProvider};
use nixops4_resource::schema::v0;
use serde::Deserialize;
use serde_json::Value;
use std::fs;
use std::path::Path;

struct FixtureResourceProvider;

/// Inputs of `stateful_state_file`, which `nix/providers/fixture.nix` describes.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
struct StatefulStateFileInProperties {
    name: String,
    #[serde(default)]
    refuse_state_event: bool,
    #[serde(default)]
    new_private_state: Option<Value>,
    #[serde(default)]
    expected_prior: Option<PrivateStateExpectation>,
    #[serde(default)]
    expect_own_private_state: Option<PrivateStateExpectation>,
}

/// Deserialise a resource's input properties, the way
/// `nixops4-resources-local` does, so that each resource type here needs
/// only name the struct it wants.
fn parse_inputs<T: for<'de> Deserialize<'de>>(
    raw: &v0::InputProperties,
    resource_type: &str,
) -> Result<T> {
    serde_json::from_value(Value::Object(raw.0.clone().into_iter().collect()))
        .with_context(|| format!("parsing {} inputs", resource_type))
}

/// Refuse a create without state.
///
/// A type that declares `requireState = true` must fail a create without
/// state: see `isStateful` in doc/manual/src/resource-provider/interface.md.
fn require_stateful(is_stateful: bool, resource_type: &str) -> Result<()> {
    if !is_stateful {
        bail!(
            "fixture provider: {} requires state (isStateful must be true)",
            resource_type
        );
    }
    Ok(())
}

/// Inputs of `undestroyable`; see `nix/providers/fixture.nix`.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
struct UndestroyableInProperties {
    reason: String,
}

/// Read the stored state document, defaulting to the empty-state
/// skeleton when the file does not exist yet.
fn read_state_document(path: &str) -> Result<Value> {
    match fs::read_to_string(path) {
        Ok(contents) => serde_json::from_str(&contents)
            .with_context(|| format!("parsing state document {}", path)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            Ok(nixops4_resource::state::empty_state())
        }
        Err(e) => Err(e).with_context(|| format!("reading state document {}", path)),
    }
}

fn write_state_document(path: &str, state: &Value) -> Result<()> {
    let contents = serde_json::to_string_pretty(state).context("serialising state document")?;
    fs::write(path, contents).with_context(|| format!("writing state document {}", path))
}

/// A private-state expectation, described in `nix/providers/fixture.nix`.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
struct PrivateStateExpectation {
    #[serde(default)]
    value: Option<Value>,
}

/// Assert that the private state NixOps4 handed back with the resource is
/// what the deployment said to expect.
fn assert_private_state(
    expected: Option<&PrivateStateExpectation>,
    resource: &v0::ExtantResource,
    op: &str,
) -> Result<()> {
    let Some(expected) = expected else {
        return Ok(());
    };
    let actual = resource.private_state.value();
    if actual != expected.value.as_ref() {
        bail!(
            "{} ({}): expected private state {:?}, got {:?}",
            resource.type_.as_str(),
            op,
            expected.value,
            actual
        );
    }
    Ok(())
}

/// Inputs of `stateless_private_state`, described in `nix/providers/fixture.nix`.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
struct StatelessPrivateStateInProperties {
    #[serde(default)]
    new_private_state: Option<Value>,
}

/// Inputs of `private_state_echo`, described in `nix/providers/fixture.nix`.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
struct PrivateStateEchoInProperties {
    new_private_state: Option<Value>,
    #[serde(default)]
    expected_prior: Option<PrivateStateExpectation>,
}

impl ResourceProvider for FixtureResourceProvider {
    async fn create(
        &self,
        request: v0::CreateResourceRequest,
    ) -> Result<v0::CreateResourceResponse> {
        match request.type_.as_str() {
            "private_state_echo" => {
                require_stateful(request.is_stateful, request.type_.as_str())?;
                let p = parse_inputs::<PrivateStateEchoInProperties>(
                    &request.input_properties,
                    request.type_.as_str(),
                )?;
                Ok(v0::CreateResourceResponse {
                    output_properties: v0::OutputProperties(Default::default()),
                    private_state: p.new_private_state.into(),
                })
            }
            "stateful_state_file" => {
                require_stateful(request.is_stateful, request.type_.as_str())?;
                let p = parse_inputs::<StatefulStateFileInProperties>(
                    &request.input_properties,
                    request.type_.as_str(),
                )?;
                // Materialise the document, so that a later `state_read`
                // has something to read even before the first event.
                if !Path::new(p.name.as_str()).exists() {
                    write_state_document(p.name.as_str(), &nixops4_resource::state::empty_state())?;
                }
                Ok(v0::CreateResourceResponse {
                    output_properties: v0::OutputProperties(Default::default()),
                    private_state: p.new_private_state.into(),
                })
            }
            // No `require_stateful`: this type exists for the stateless case.
            "stateless_private_state" => {
                let p = parse_inputs::<StatelessPrivateStateInProperties>(
                    &request.input_properties,
                    request.type_.as_str(),
                )?;
                Ok(v0::CreateResourceResponse {
                    output_properties: v0::OutputProperties(Default::default()),
                    private_state: p.new_private_state.into(),
                })
            }
            "undestroyable" => {
                require_stateful(request.is_stateful, request.type_.as_str())?;
                parse_inputs::<UndestroyableInProperties>(
                    &request.input_properties,
                    request.type_.as_str(),
                )?;
                Ok(v0::CreateResourceResponse {
                    output_properties: v0::OutputProperties(Default::default()),
                    private_state: v0::PrivateState::NONE,
                })
            }
            t => bail!("fixture provider: unknown resource type {}", t),
        }
    }

    async fn update(
        &self,
        request: v0::UpdateResourceRequest,
    ) -> Result<v0::UpdateResourceResponse> {
        match request.resource.type_.as_str() {
            "private_state_echo" => {
                let p = parse_inputs::<PrivateStateEchoInProperties>(
                    &request.input_properties,
                    request.resource.type_.as_str(),
                )?;
                assert_private_state(p.expected_prior.as_ref(), &request.resource, "update")?;
                Ok(v0::UpdateResourceResponse {
                    output_properties: v0::OutputProperties(Default::default()),
                    private_state: p.new_private_state.into(),
                })
            }
            "stateful_state_file" => {
                let p = parse_inputs::<StatefulStateFileInProperties>(
                    &request.input_properties,
                    request.resource.type_.as_str(),
                )?;
                assert_private_state(p.expected_prior.as_ref(), &request.resource, "update")?;
                Ok(v0::UpdateResourceResponse {
                    output_properties: v0::OutputProperties(Default::default()),
                    private_state: p.new_private_state.into(),
                })
            }
            "undestroyable" => {
                parse_inputs::<UndestroyableInProperties>(
                    &request.input_properties,
                    request.resource.type_.as_str(),
                )?;
                Ok(v0::UpdateResourceResponse {
                    output_properties: v0::OutputProperties(Default::default()),
                    private_state: v0::PrivateState::NONE,
                })
            }
            t => bail!("fixture provider: unknown resource type {}", t),
        }
    }

    async fn state_read(
        &self,
        request: v0::StateResourceReadRequest,
    ) -> Result<v0::StateResourceReadResponse> {
        match request.resource.type_.as_str() {
            "stateful_state_file" => {
                let p = parse_inputs::<StatefulStateFileInProperties>(
                    &request.resource.input_properties,
                    request.resource.type_.as_str(),
                )?;
                assert_private_state(
                    p.expect_own_private_state.as_ref(),
                    &request.resource,
                    "state_read",
                )?;
                let state = read_state_document(p.name.as_str())?;
                Ok(v0::StateResourceReadResponse {
                    state: Some(
                        serde_json::from_value(state)
                            .context("state document is not a JSON object")?,
                    ),
                })
            }
            t => bail!("fixture provider: state_read on resource type {}", t),
        }
    }

    async fn state_event(
        &self,
        request: v0::StateResourceEvent,
    ) -> Result<v0::StateResourceEventResponse> {
        match request.resource.type_.as_str() {
            "stateful_state_file" => {
                let p = parse_inputs::<StatefulStateFileInProperties>(
                    &request.resource.input_properties,
                    request.resource.type_.as_str(),
                )?;
                if p.refuse_state_event {
                    bail!(
                        "stateful_state_file {}: refusing the state event, as the deployment asked",
                        p.name
                    );
                }
                assert_private_state(
                    p.expect_own_private_state.as_ref(),
                    &request.resource,
                    "state_event",
                )?;
                let mut state = read_state_document(p.name.as_str())?;
                json_patch::patch(&mut state, &request.patch.0).context("applying state patch")?;
                write_state_document(p.name.as_str(), &state)?;
                Ok(v0::StateResourceEventResponse {})
            }
            t => bail!("fixture provider: state_event on resource type {}", t),
        }
    }

    async fn destroy(
        &self,
        request: v0::DestroyResourceRequest,
    ) -> Result<v0::DestroyResourceResponse> {
        match request.resource.type_.as_str() {
            "private_state_echo" => {
                // The inputs are the recorded ones, so `expected_prior` is
                // the value that was declared at the last create or update.
                let p = parse_inputs::<PrivateStateEchoInProperties>(
                    &request.resource.input_properties,
                    request.resource.type_.as_str(),
                )?;
                assert_private_state(p.expected_prior.as_ref(), &request.resource, "destroy")?;
                Ok(v0::DestroyResourceResponse {})
            }
            "stateful_state_file" => {
                // A real state resource should check that it's not tracking any live
                // resources anymore, but we don't need that behavior here.
                // That's tested with/for local's state_file just fine.
                let p = parse_inputs::<StatefulStateFileInProperties>(
                    &request.resource.input_properties,
                    request.resource.type_.as_str(),
                )?;
                assert_private_state(
                    p.expect_own_private_state.as_ref(),
                    &request.resource,
                    "destroy",
                )?;
                // Removing the document is what makes a destroy observable.
                match fs::remove_file(p.name.as_str()) {
                    Ok(()) => {}
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                    Err(e) => {
                        return Err(e)
                            .with_context(|| format!("removing state document {}", p.name))
                    }
                }
                Ok(v0::DestroyResourceResponse {})
            }
            "undestroyable" => {
                let p = parse_inputs::<UndestroyableInProperties>(
                    &request.resource.input_properties,
                    request.resource.type_.as_str(),
                )?;
                bail!("fixture provider: refusing to destroy: {}", p.reason)
            }
            t => bail!("fixture provider: unknown resource type {}", t),
        }
    }
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    run_main(FixtureResourceProvider).await;
}
