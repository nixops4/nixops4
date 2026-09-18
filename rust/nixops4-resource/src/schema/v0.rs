mod generated {
    // This module only contains generated code.
    #![allow(clippy::all)]
    include!(concat!(env!("OUT_DIR"), "/generated/schema/resource/v0.rs"));
}
pub use generated::*;

impl PrivateState {
    /// No private state. The protocol writes this as `null`, and requires the
    /// field, so that an omission is a protocol error rather than a silent
    /// clearing of what a provider wrote before.
    pub const NONE: PrivateState = PrivateState(serde_json::Value::Null);

    /// What the provider wrote, where it wrote anything.
    pub fn value(&self) -> Option<&serde_json::Value> {
        match &self.0 {
            serde_json::Value::Null => None,
            value => Some(value),
        }
    }
}

impl From<Option<serde_json::Value>> for PrivateState {
    fn from(value: Option<serde_json::Value>) -> Self {
        PrivateState(value.unwrap_or(serde_json::Value::Null))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    #[test]
    fn examples_v0_create_resource_request() {
        let json = include_str!("../../examples/v0/CreateResourceRequest.json");
        let _value: CreateResourceRequest = serde_json::from_str(json).unwrap();
        assert_eq!(
            _value,
            CreateResourceRequest {
                type_: ResourceType("file".to_string()),
                input_properties: InputProperties(serde_json::Map::from_iter(vec![
                    ("path".to_string(), Value::String("pubkey.txt".to_string())),
                    (
                        "content".to_string(),
                        Value::String("ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQD".to_string())
                    ),
                ])),
                is_stateful: false,
            }
        );
    }

    #[test]
    fn examples_v0_create_resource_response() {
        let json = include_str!("../../examples/v0/CreateResourceResponse.json");
        let _value: CreateResourceResponse = serde_json::from_str(json).unwrap();
        assert_eq!(
            _value,
            CreateResourceResponse {
                output_properties: OutputProperties(serde_json::Map::from_iter(vec![
                    ("id".to_string(), Value::String("vm-12w94ty8".to_string())),
                    (
                        "interfaces".to_string(),
                        object_from_iter(vec![(
                            "eth0".to_string(),
                            object_from_iter(vec![(
                                "ipv4".to_string(),
                                Value::String("198.51.100.11".to_string())
                            )])
                        )])
                    )
                ])),
                private_state: PrivateState::NONE,
            }
        );
    }

    #[test]
    fn extant_resource_reads_private_state() {
        let json = r#"{
            "type": "file",
            "inputProperties": { "path": "p" },
            "privateState": { "schemaVersion": 3, "cookies": [1, 2] }
        }"#;
        let value: ExtantResource = serde_json::from_str(json).unwrap();
        let expected_private = serde_json::json!({
            "schemaVersion": 3,
            "cookies": [1, 2]
        });
        assert_eq!(value.private_state, PrivateState(expected_private));
    }

    #[test]
    fn create_resource_response_carries_new_private_state() {
        let json = r#"{
            "outputProperties": { "id": "x" },
            "privateState": "opaque-blob-goes-here"
        }"#;
        let value: CreateResourceResponse = serde_json::from_str(json).unwrap();
        assert_eq!(
            value.private_state,
            PrivateState(Value::String("opaque-blob-goes-here".to_string()))
        );
    }

    #[test]
    fn update_resource_response_carries_new_private_state() {
        let json = r#"{
            "outputProperties": { "id": "x" },
            "privateState": [1, 2, 3]
        }"#;
        let value: UpdateResourceResponse = serde_json::from_str(json).unwrap();
        assert_eq!(
            value.private_state,
            PrivateState(serde_json::json!([1, 2, 3]))
        );
    }

    #[test]
    fn update_resource_response_null_is_no_private_state() {
        let json = r#"{ "outputProperties": {}, "privateState": null }"#;
        let value: UpdateResourceResponse = serde_json::from_str(json).unwrap();
        assert_eq!(value.private_state, PrivateState::NONE);
        assert_eq!(value.private_state.value(), None);
    }

    /// The field is required, so that a provider cannot clear the private
    /// state NixOps4 stores by leaving the field out of one response.
    #[test]
    fn update_resource_response_without_private_state_is_rejected() {
        let json = r#"{ "outputProperties": {} }"#;
        let error = serde_json::from_str::<UpdateResourceResponse>(json)
            .expect_err("expected the field to be required");
        assert_eq!(
            error.to_string(),
            "missing field `privateState` at line 1 column 26"
        );
    }

    #[test]
    fn create_resource_response_without_private_state_is_rejected() {
        let json = r#"{ "outputProperties": {} }"#;
        let error = serde_json::from_str::<CreateResourceResponse>(json)
            .expect_err("expected the field to be required");
        assert_eq!(
            error.to_string(),
            "missing field `privateState` at line 1 column 26"
        );
    }

    #[test]
    fn extant_resource_without_private_state_is_rejected() {
        let json = r#"{ "type": "file", "inputProperties": {} }"#;
        let error = serde_json::from_str::<ExtantResource>(json)
            .expect_err("expected the field to be required");
        assert_eq!(
            error.to_string(),
            "missing field `privateState` at line 1 column 41"
        );
    }

    #[test]
    fn private_state_of_null_is_none() {
        assert_eq!(PrivateState::from(None).value(), None);
        assert_eq!(PrivateState::from(Some(Value::Null)).value(), None);
        let value = Value::String("x".to_string());
        assert_eq!(
            PrivateState::from(Some(value.clone())).value(),
            Some(&value)
        );
    }

    fn object_from_iter<T: IntoIterator<Item = (String, Value)>>(x: T) -> Value {
        Value::Object(serde_json::Map::from_iter(x))
    }
}
