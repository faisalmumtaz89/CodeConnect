//! A Claude account the person allowed in sandboxes: `claude setup-token` gives a token for a year that only runs Claude
//! Code. It is kept apart from the account's own sign-in, which stays as it is, and goes with the account.

use super::*;
use anyhow::{Context, Result};
use protocol::secret::Redacted;

pub(super) const SETUP: [&str; 1] = ["setup-token"];
const YEAR: std::time::Duration = std::time::Duration::from_secs(365 * 24 * 60 * 60);

fn kept_at(account: &str) -> PathBuf {
    protocol::root_dir().join("sandbox-tokens").join(account)
}

/// The token kept for the account `id`, until its year is over.
pub(crate) fn token(id: &str) -> Option<Redacted> {
    let path = kept_at(id);
    let made = std::fs::metadata(&path).ok()?.modified().ok()?;
    if made.elapsed().is_ok_and(|age| age > YEAR) {
        return None;
    }
    std::fs::read_to_string(path).ok().map(Redacted::from)
}

pub(crate) fn keep(id: &str, token: &str) -> std::io::Result<()> {
    crate::sandbox_signin::keep(&kept_at(id), token)
}

pub(crate) fn forget(id: &str) {
    let _ = std::fs::remove_file(kept_at(id));
}

/// Ask the person to allow the Claude account `target` in sandboxes, in their browser, and keep the token that gives.
/// It runs in a home of its own, so the account's sign-in is not touched.
#[allow(clippy::too_many_arguments)]
pub(super) async fn allow(
    store: &crate::store::Store,
    signs: &Arc<SignIns>,
    env: &HashMap<OsString, OsString>,
    agents: Agents<'_>,
    target: Option<String>,
    request: &str,
    wait: std::time::Duration,
    prompt: Option<runner::Prompt>,
) -> Result<String> {
    let account = store
        .accounts()?
        .into_iter()
        .find(|row| Some(&row.id) == target.as_ref() && row.agent == "claude")
        .context("That account is no longer on this computer.")?;
    let claude = agents
        .path("claude")
        .context("Claude Code isn't installed on this computer.")?;
    let row = Account {
        slot_id: protocol::uid::new()?,
        ..account
    };
    store.stage_slot("claude", &row.slot_id)?;
    let home =
        AccountEnv::for_account(&protocol::root_dir(), &row)?.context("the account's home")?;
    let said = login_in_slot(
        store,
        signs,
        env,
        claude,
        request.to_owned(),
        &row,
        &home,
        wait,
        prompt,
        &SETUP,
    )
    .await?
    .await
    .context("Sign-in ended before it finished.")??;
    let token = said
        .split_whitespace()
        .find(|word| word.starts_with("sk-ant-oat"))
        .context("Claude Code gave no token. Try again.")?;
    keep(&row.id, token)?;
    Ok(row.id)
}
