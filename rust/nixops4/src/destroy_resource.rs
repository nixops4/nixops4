use crate::{
    application,
    interrupt::InterruptState,
    provider,
    work::{
        destroy_and_forget, get_resource_provider_info, resolve_resource_path, unapplied_resource,
        MutationCapability, READ_ONLY,
    },
    Options,
};
use anyhow::{bail, Context, Result};
use nixops4_core::eval_api::ComponentPath;

/// Destroy a resource, i.e. removing whatever it represents and dropping it from the state.
///
/// Consists of two phases:
/// 1. Read-only eval queries ([`READ_ONLY`]) to gather provider info, state
///    resource info, and current resource state.
/// 2. Call destroy imperatively, without the work scheduling abstractions
pub(crate) async fn destroy_resource(
    interrupt_state: &InterruptState,
    options: &Options,
    resource_path: &ComponentPath,
    yes_destroy_state: bool,
) -> Result<()> {
    let resource_path = resource_path.clone();

    application::with_eval(interrupt_state, options, |_, tasks| async move {
        let resource_id = resolve_resource_path(&tasks, &resource_path).await?;
        let provider_info =
            get_resource_provider_info(&tasks, resource_id, resource_path.clone(), READ_ONLY)
                .await?
                .await
                .with_context(|| format!("Failed to get provider info for {}", resource_path))?;

        // Destroying it drops the records of the resources it holds, which a
        // destroy of those needs, and which afterwards say that they are gone.
        if provider_info.provides_state && !yes_destroy_state {
            bail!(
                "Refusing to destroy {}, which holds the records of other resources. \
                 Pass --yes-destroy-state to destroy it anyway.",
                resource_path
            );
        }

        // Starting the provider draws on no part of the state, so it runs while
        // the state is read.
        let (gathered, started_provider) = tokio::join!(
            unapplied_resource(&tasks, resource_id, &resource_path, &provider_info),
            provider::start_provider(&provider_info),
        );
        let (extant_resource, state_handle) = gathered?;
        let resource_provider = started_provider.context("Failed to start resource provider")?;

        // This command is what the user asked for, so this is where the
        // capability to mutate is minted.
        destroy_and_forget(
            &resource_path,
            extant_resource,
            state_handle,
            resource_provider,
            MutationCapability,
        )
        .await?;

        eprintln!("Destroyed resource {}", resource_path);

        Ok(())
    })
    .await
}
