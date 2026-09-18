use std::fs::OpenOptions;
use std::io::{self, Write};
use std::path::Path;

use anyhow::{bail, Context, Result};
use chrono::Utc;
use nixops4_resource::framework::run_main;
use nixops4_resource::schema::v0;
use serde::Deserialize;
use serde_json::Value;

mod state;
use state::{StateEvent, StateEventMeta, StateEventStream, StateHandle, WaitMonitor};

struct LocalResourceProvider {}

/// The path of a file that a resource manages. It is not empty, so that
/// every operation has a file to work on.
#[derive(Debug, Clone, PartialEq, Eq)]
struct FileName(String);

impl<'de> Deserialize<'de> for FileName {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let name = String::deserialize(deserializer)?;
        if name.is_empty() {
            return Err(serde::de::Error::custom("the name must not be empty"));
        }
        Ok(FileName(name))
    }
}

impl FileName {
    fn as_str(&self) -> &str {
        &self.0
    }

    fn as_path(&self) -> &Path {
        Path::new(&self.0)
    }
}

impl std::fmt::Display for FileName {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl AsRef<Path> for FileName {
    fn as_ref(&self) -> &Path {
        self.as_path()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Deserialize)]
struct FileInProperties {
    name: FileName,
    contents: String,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
struct FileOutProperties {}

#[derive(Debug, Clone, PartialEq, Eq, serde::Deserialize)]
struct ExecInProperties {
    executable: String,
    args: Vec<String>,
    stdin: Option<String>,
    #[serde(default)]
    once: bool,
    // TODO parseJSON: bool  (for convenience and presentation purposes)
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
struct ExecOutProperties {
    stdout: String,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Deserialize)]
struct MemoInProperties {
    initialize_with: Value,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
struct MemoOutProperties {
    value: Value,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Deserialize)]
struct StateFileInProperties {
    name: FileName,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
struct StateFileOutProperties {}

impl nixops4_resource::framework::ResourceProvider for LocalResourceProvider {
    async fn create(
        &self,
        request: v0::CreateResourceRequest,
    ) -> Result<v0::CreateResourceResponse> {
        match request.type_.as_str() {
            "file" => do_create(request, |p: FileInProperties| {
                std::fs::write(&p.name, &p.contents)?;
                Ok(FileOutProperties {})
            }),
            "exec" => {
                let is_stateful = request.is_stateful;
                do_create(request, |p: ExecInProperties| {
                    if p.once && !is_stateful {
                        bail!("exec resource with once=true requires state (use isStateful)");
                    }
                    run_exec(p)
                })
            }
            "memo" => {
                if !request.is_stateful {
                    bail!("memo resources require state (isStateful must be true)");
                }
                do_create(request, |p: MemoInProperties| {
                    // A stateful resource that is initialized upon creation and
                    // not modified afterwards, except perhaps through a manual
                    // operation or a migration of sorts
                    Ok(MemoOutProperties {
                        value: p.initialize_with,
                    })
                })
            }
            "state_file" => do_create(request, |p: StateFileInProperties| {
                // Validate the first entry
                let r = OpenOptions::new()
                    .read(true)
                    .write(false)
                    .create(false)
                    .open(&p.name);

                match r {
                    Ok(file) => {
                        // Check the first event
                        StateEventStream::open_from_reader(io::BufReader::new(file))?;
                    }
                    Err(e) => {
                        // If the file doesn't exist, we can create it
                        if e.kind() == io::ErrorKind::NotFound {
                            StateHandle::open(&p.name, true)?;
                        } else {
                            bail!("Could not open state file: {}", e);
                        }
                    }
                }
                Ok(StateFileOutProperties {})
            }),
            t => bail!(
                "LocalResourceProvider::create: unknown resource type: {}",
                t
            ),
        }
    }

    async fn update(
        &self,
        request: v0::UpdateResourceRequest,
    ) -> Result<v0::UpdateResourceResponse> {
        match request.resource.type_.as_str() {
            "file" => {
                bail!("Internal error: update called on stateless file resource");
            }
            "exec" => do_update(&request, |p: ExecInProperties| {
                if p.once {
                    let previous_output_properties = request.resource.output_properties.as_ref().ok_or_else(|| {
                        anyhow::anyhow!("The update operation on an exec resource with once=true requires previous output properties (received None)")
                    })?;
                    let previous: ExecOutProperties =
                        serde_json::from_value(Value::Object(previous_output_properties.0.clone()))
                            .with_context(|| {
                                "Could not deserialize output properties for exec resource"
                            })?;
                    Ok(previous)
                } else {
                    run_exec(p)
                }
            }),
            "state_file" => {
                bail!("Internal error: update called on stateless state_file resource");
            }
            "memo" => do_update(&request, |_p: MemoInProperties| {
                let previous_output_properties = request.resource.output_properties.as_ref().ok_or_else(|| {
                        anyhow::anyhow!("The update operation on a memo resource requires that the output properties are set")
                    })?;
                let previous_output_properties: MemoOutProperties =
                    serde_json::from_value(Value::Object(
                        previous_output_properties
                            .iter()
                            .map(|(k, v)| (k.clone(), v.clone()))
                            .collect(),
                    ))
                    .with_context(|| {
                        format!(
                            "Could not deserialize output properties for {} resource",
                            request.resource.type_
                        )
                    })?;
                Ok(MemoOutProperties {
                    value: previous_output_properties.value,
                })
            }),
            t => bail!(
                "LocalResourceProvider::update: unknown resource type: {}",
                t
            ),
        }
    }

    async fn state_read(
        &self,
        request: v0::StateResourceReadRequest,
    ) -> Result<v0::StateResourceReadResponse> {
        match request.resource.type_.as_str() {
            "state_file" => {
                let inputs = parse_input_properties::<StateFileInProperties>(
                    &request.resource.input_properties,
                    &request.resource.type_,
                )?;

                let file = OpenOptions::new()
                    .read(true)
                    .open(inputs.name.as_str())
                    .with_context(|| format!("Could not open state file {}", inputs.name))?;
                let locking = fd_lock::RwLock::new(file);
                let read_guard = {
                    let mon = WaitMonitor::new("Waiting for state file read lock".to_owned());
                    let g = locking.read()?;
                    mon.done();
                    g
                };

                let stream = StateEventStream::open_from_reader(io::BufReader::new(&*read_guard))?;
                let mut state = serde_json::json!({});
                state::apply_state_events(&mut state, stream)?;
                drop(read_guard);
                Ok(v0::StateResourceReadResponse {
                    state: serde_json::from_value(state)?,
                })
            }
            t => bail!(
                "LocalResourceProvider::state_read: unknown resource type: {}",
                t
            ),
        }
    }

    async fn state_event(
        &self,
        request: v0::StateResourceEvent,
    ) -> Result<v0::StateResourceEventResponse> {
        match request.resource.type_.as_str() {
            "state_file" => {
                let inputs = parse_input_properties::<StateFileInProperties>(
                    &request.resource.input_properties,
                    &request.resource.type_,
                )?;
                let mut handle = StateHandle::open(inputs.name.as_str(), false)?;

                handle.append(&[&StateEvent {
                    meta: StateEventMeta {
                        time: Utc::now().to_rfc3339(),
                        other_fields: serde_json::json!({
                            "event": request.event,
                        }),
                    },
                    patch: request.patch,
                }])?;
                Ok(v0::StateResourceEventResponse {})
            }
            t => bail!(
                "LocalResourceProvider::state_event: unknown resource type: {}",
                t
            ),
        }
    }

    async fn destroy(
        &self,
        request: v0::DestroyResourceRequest,
    ) -> Result<v0::DestroyResourceResponse> {
        match request.resource.type_.as_str() {
            "file" => {
                let inputs = parse_input_properties::<FileInProperties>(
                    &request.resource.input_properties,
                    &request.resource.type_,
                )?;
                remove_file_if_present(inputs.name.as_str())?;
                Ok(v0::DestroyResourceResponse {})
            }
            // An optional destroy command could be implemented.
            "exec" => Ok(v0::DestroyResourceResponse {}),
            // A memo is only state, so this destroy has nothing else to do.
            "memo" => Ok(v0::DestroyResourceResponse {}),
            "state_file" => {
                let inputs = parse_input_properties::<StateFileInProperties>(
                    &request.resource.input_properties,
                    &request.resource.type_,
                )?;
                // Avoid orphaning any resource this file still records.
                // The lock orders this check and the removal against another
                // writer's append: either the append is in what this reads, or
                // it comes after the unlink. The second case still orphans the
                // resource, because that writer has a descriptor on the
                // unlinked file and its append succeeds. This lock is for the
                // integrity of the event stream, not for mutual exclusion
                // between commands.
                // FIXME: a lock file of its own, so that an apply and a
                //        destroy of the same state file exclude each other.
                //
                // Opened for append because an exclusive lock on NFS needs
                // the file open for writing: see "NFS details" in flock(2).
                let r = OpenOptions::new()
                    .read(true)
                    .append(true)
                    .open(inputs.name.as_str());
                match r {
                    Ok(file) => {
                        let mut locking = fd_lock::RwLock::new(file);
                        let write_guard = {
                            let mon =
                                WaitMonitor::new("Waiting for state file write lock".to_owned());
                            let g = locking.write()?;
                            mon.done();
                            g
                        };

                        let stream =
                            StateEventStream::open_from_reader(io::BufReader::new(&*write_guard))?;
                        let mut state = serde_json::json!({});
                        state::apply_state_events(&mut state, stream)?;
                        let records_any = state_records_any_resource(&state, "its state")
                            .with_context(|| {
                                format!(
                                    "Refusing to destroy state file {}: cannot tell whether it still records resources",
                                    inputs.name
                                )
                            })?;
                        if records_any {
                            bail!(
                                "Refusing to destroy state file {}: it still records resources; destroy those first",
                                inputs.name
                            );
                        }
                        remove_file_if_present(inputs.name.as_str())?;
                    }
                    // Already gone, so this destroy has nothing to do.
                    Err(e) if e.kind() == io::ErrorKind::NotFound => {}
                    Err(e) => {
                        return Err(e)
                            .with_context(|| format!("Could not open state file {}", inputs.name))
                    }
                }
                Ok(v0::DestroyResourceResponse {})
            }
            t => bail!(
                "LocalResourceProvider::destroy: unknown resource type: {}",
                t
            ),
        }
    }
}

/// Whether the state document at `at` records any resource, refusing a
/// document that does not carry nixops4's marker.
///
/// Only the root carries `_type`, so the walk below does not look for it.
fn state_records_any_resource(state: &Value, at: &str) -> Result<bool> {
    let obj = state
        .as_object()
        .with_context(|| format!("{} is not an object", at))?;
    match obj.get("_type").and_then(serde_json::Value::as_str) {
        Some("nixopsState") => {}
        Some(other) => bail!("{} has _type {}, and not nixopsState", at, other),
        None => bail!("{} has no `_type`, so it is not a nixops state", at),
    }
    records_any_resource(state, at)
}

/// Whether a materialized state document records any resource.
///
/// Anything that is not a state document is an error, not an empty document:
/// this check is what stands between a destroy and an orphaned resource.
///
/// It requires `resources` and `deployments` at every level, as nixops4
/// writes them. nixops4's own reader defaults both keys, so this is the
/// stricter of the two, on purpose: a document of a shape this does not
/// recognise may record a resource that it would not find. `at` says which
/// document, for the error messages; it reads inside the caller's own
/// context, which names the file.
fn records_any_resource(state: &Value, at: &str) -> Result<bool> {
    let obj = state
        .as_object()
        .with_context(|| format!("{} is not an object", at))?;

    let resources = obj
        .get("resources")
        .with_context(|| format!("{} has no `resources`", at))?
        .as_object()
        .with_context(|| format!("`resources` of {} is not an object", at))?;
    if !resources.is_empty() {
        return Ok(true);
    }

    let deployments = obj
        .get("deployments")
        .with_context(|| format!("{} has no `deployments`", at))?
        .as_object()
        .with_context(|| format!("`deployments` of {} is not an object", at))?;
    for (name, deployment) in deployments {
        if records_any_resource(deployment, &format!("deployment {} of {}", name, at))? {
            return Ok(true);
        }
    }
    Ok(false)
}

/// Remove a file, treating an already absent one as success.
fn remove_file_if_present(name: &str) -> Result<()> {
    match std::fs::remove_file(name) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(e).with_context(|| format!("Could not remove {}", name)),
    }
}

fn run_exec(p: ExecInProperties) -> Result<ExecOutProperties> {
    let mut command = std::process::Command::new(&p.executable);
    command.args(&p.args);

    let in_stdio = if p.stdin.is_some() {
        std::process::Stdio::piped()
    } else {
        std::process::Stdio::null()
    };

    let mut child = command
        .stdin(in_stdio)
        .stdout(std::process::Stdio::piped())
        .spawn()
        .with_context(|| {
            format!(
                "Could not spawn resource provider process: {}",
                p.executable
            )
        })?;

    if let Some(stdinstr) = p.stdin {
        child
            .stdin
            .as_mut()
            .unwrap()
            .write_all(stdinstr.as_bytes())?;
    }

    // Read stdout
    let output = child.wait_with_output()?;
    let stdout = String::from_utf8(output.stdout)?;

    if output.status.success() {
        Ok(ExecOutProperties { stdout })
    } else {
        bail!(
            "Local resource process failed with exit code: {}",
            output.status
        )
    }
}

fn do_create<In: for<'de> Deserialize<'de>, Out: serde::Serialize>(
    request: v0::CreateResourceRequest,
    f: impl Fn(In) -> Result<Out>,
) -> std::prelude::v1::Result<v0::CreateResourceResponse, anyhow::Error> {
    let parsed_properties: In = serde_json::from_value(Value::Object(
        request.input_properties.0.into_iter().collect(),
    ))
    .with_context(|| {
        format!(
            "Could not deserialize input properties for {} resource",
            request.type_
        )
    })?;

    let out = f(parsed_properties)?;

    let out_value = serde_json::to_value(out)?;

    let out_object = match out_value {
        Value::Object(o) => o,
        _ => bail!("Expected object as output"),
    };

    let out_properties = out_object.into_iter().collect();

    Ok(v0::CreateResourceResponse {
        output_properties: v0::OutputProperties(out_properties),
        private_state: v0::PrivateState::NONE,
    })
}

fn do_update<In: for<'de> Deserialize<'de>, Out: serde::Serialize>(
    request: &v0::UpdateResourceRequest,
    f: impl Fn(In) -> Result<Out>,
) -> std::prelude::v1::Result<v0::UpdateResourceResponse, anyhow::Error> {
    let parsed_properties: In = serde_json::from_value(Value::Object(
        request
            .input_properties
            .0
            .iter()
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect(),
    ))
    .with_context(|| {
        format!(
            "Could not deserialize input properties for {} resource",
            request.resource.type_
        )
    })?;

    let out = f(parsed_properties)?;

    let out_value = serde_json::to_value(out)?;

    let out_object = match out_value {
        Value::Object(o) => o,
        _ => bail!("Expected object as output"),
    };

    let out_properties = out_object.into_iter().collect();

    Ok(v0::UpdateResourceResponse {
        output_properties: v0::OutputProperties(out_properties),
        private_state: v0::PrivateState::NONE,
    })
}

fn parse_input_properties<T: for<'de> Deserialize<'de>>(
    input_properties: &serde_json::Map<String, serde_json::Value>,
    resource_type: &str,
) -> Result<T> {
    serde_json::from_value(serde_json::Value::Object(input_properties.clone())).with_context(|| {
        format!(
            "Could not deserialize input properties for {} resource",
            resource_type
        )
    })
}

#[tokio::main]
async fn main() {
    run_main(LocalResourceProvider {}).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use nixops4_resource::framework::ResourceProvider;
    use std::io::Write;

    #[test]
    fn records_any_resource_ignores_an_empty_state() {
        let state = serde_json::json!({
            "_type": "nixopsState",
            "resources": {},
            "deployments": { "dep": { "resources": {}, "deployments": {} } },
        });
        assert!(!records_any_resource(&state, "its state").unwrap());
    }

    #[test]
    fn records_any_resource_sees_a_top_level_resource() {
        let state = serde_json::json!({
            "resources": { "a": { "type": "file" } },
            "deployments": {},
        });
        assert!(records_any_resource(&state, "its state").unwrap());
    }

    #[test]
    fn records_any_resource_sees_a_deeply_nested_resource() {
        let state = serde_json::json!({
            "resources": {},
            "deployments": { "dep": {
                "resources": {},
                "deployments": { "inner": {
                    "resources": { "thing": { "type": "memo" } },
                    "deployments": {},
                } },
            } },
        });
        assert!(records_any_resource(&state, "its state").unwrap());
    }

    /// The error of `records_any_resource` on a document it cannot read.
    fn records_any_resource_error(state: &Value) -> String {
        records_any_resource(state, "its state")
            .expect_err("expected an error")
            .to_string()
    }

    #[test]
    fn records_any_resource_rejects_a_document_that_is_not_an_object() {
        assert_eq!(
            records_any_resource_error(&serde_json::json!([])),
            "its state is not an object"
        );
    }

    #[test]
    fn records_any_resource_rejects_a_document_without_resources() {
        assert_eq!(
            records_any_resource_error(&serde_json::json!({ "deployments": {} })),
            "its state has no `resources`"
        );
    }

    #[test]
    fn records_any_resource_rejects_resources_that_are_not_an_object() {
        assert_eq!(
            records_any_resource_error(&serde_json::json!({ "resources": [] })),
            "`resources` of its state is not an object"
        );
    }

    #[test]
    fn records_any_resource_rejects_a_document_without_deployments() {
        assert_eq!(
            records_any_resource_error(&serde_json::json!({ "resources": {} })),
            "its state has no `deployments`"
        );
    }

    #[test]
    fn records_any_resource_rejects_deployments_that_are_not_an_object() {
        assert_eq!(
            records_any_resource_error(&serde_json::json!({ "resources": {}, "deployments": 1 })),
            "`deployments` of its state is not an object"
        );
    }

    #[test]
    fn records_any_resource_names_the_nested_deployment_it_cannot_read() {
        assert_eq!(
            records_any_resource_error(&serde_json::json!({
                "resources": {},
                "deployments": { "dep": [] },
            })),
            "deployment dep of its state is not an object"
        );
    }

    /// The error of `state_records_any_resource` on a document it refuses.
    fn state_records_any_resource_error(state: &Value) -> String {
        state_records_any_resource(state, "its state")
            .expect_err("expected an error")
            .to_string()
    }

    #[test]
    fn state_records_any_resource_rejects_a_document_of_another_type() {
        assert_eq!(
            state_records_any_resource_error(
                &serde_json::json!({ "_type": "somethingElse", "resources": {}, "deployments": {} })
            ),
            "its state has _type somethingElse, and not nixopsState"
        );
    }

    #[test]
    fn state_records_any_resource_rejects_a_document_without_the_marker() {
        assert_eq!(
            state_records_any_resource_error(
                &serde_json::json!({ "resources": {}, "deployments": {} })
            ),
            "its state has no `_type`, so it is not a nixops state"
        );
    }

    #[test]
    fn state_records_any_resource_takes_the_marked_document() {
        let state = serde_json::json!({
            "_type": "nixopsState",
            "resources": { "a": { "type": "file" } },
            "deployments": {},
        });
        assert!(state_records_any_resource(&state, "its state").unwrap());
    }

    #[tokio::test]
    async fn create_with_an_empty_name_is_refused() {
        let request = v0::CreateResourceRequest {
            type_: v0::ResourceType("file".to_string()),
            input_properties: v0::InputProperties(serde_json::Map::from_iter([
                ("name".to_string(), serde_json::json!("")),
                ("contents".to_string(), serde_json::json!("hi")),
            ])),
            is_stateful: false,
        };

        let err = LocalResourceProvider {}
            .create(request)
            .await
            .expect_err("expected an error");

        assert_eq!(
            err.to_string(),
            "Could not deserialize input properties for file resource"
        );
        assert_eq!(err.root_cause().to_string(), "the name must not be empty");
    }

    #[tokio::test]
    async fn test_state_read_invalid_state_file() {
        let mut file = tempfile::NamedTempFile::new().unwrap();
        writeln!(file, "{{ invalid json").unwrap();

        let provider = LocalResourceProvider {};
        let request = v0::StateResourceReadRequest {
            resource: v0::ExtantResource {
                type_: v0::ResourceType("state_file".to_string()),
                input_properties: v0::InputProperties(serde_json::Map::from_iter([(
                    "name".to_string(),
                    serde_json::json!(file.path().to_str().unwrap()),
                )])),
                output_properties: None,
                private_state: v0::PrivateState::NONE,
            },
        };

        let result = provider.state_read(request).await;
        let err = result.expect_err("Expected error for invalid state file");
        let msg = err.to_string();
        assert!(
            msg.contains("State file invalid"),
            "Expected 'State file invalid' in error, got: {msg}"
        );
        assert!(
            msg.contains("error parsing initial state event"),
            "Expected 'error parsing initial state event' in error, got: {msg}"
        );
    }
}
