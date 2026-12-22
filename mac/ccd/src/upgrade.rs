//! **A run on an older Claude Code or Codex than a start would now run.** A process offers the models its version
//! knows, so while one does, the session's list shows the newer version's and a model picked from it is kept as the
//! run's pick, sent to nothing. The next message that finds the run idle ends its process as the idle stop does and
//! starts it again, on the newer version, with the pick; any other relaunch takes the pick too.

use std::sync::Arc;

use protocol::agent::AgentKind;
use protocol::ws::{Applies, SettingResult};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::state::Daemon;

/// The version a start of an agent runs now, and the models it offers, as the agent's own entries.
#[derive(Clone)]
pub(crate) struct Next {
    pub(crate) version: String,
    pub(crate) models: Vec<Value>,
}

/// What the person picked for a run while its process was older: the run is due to start again while it has one.
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Pick {
    pub(crate) model: Option<String>,
    pub(crate) effort: Option<String>,
}

/// A hosted run's uid, the version its process runs and its pick.
pub(crate) type RunPick = (String, Option<String>, Option<Pick>);

/// What a message to a run with a pick does before it is sent.
pub(crate) enum Restart {
    /// The run has no pick or is at work: the message goes to its process as it is.
    No,
    /// Its process has ended: the message starts it again.
    Ready,
    /// Its process was told to stop and has not ended.
    Ending,
}

impl Daemon {
    /// The run `uid`'s pick.
    pub(crate) async fn pick(&self, uid: &str) -> Option<Pick> {
        match self.db.pick(uid.to_string()).await {
            Ok(pick) => pick,
            Err(err) => {
                crate::log_error!("{uid}: could not read what was picked for it: {err:#}");
                None
            }
        }
    }

    /// The pick is the run `uid`'s process now.
    pub(crate) async fn pick_taken(&self, uid: &str) {
        if let Err(err) = self.db.keep_pick(uid.to_string(), None).await {
            crate::log_error!("{uid}: could not clear what was picked for it: {err:#}");
        }
    }

    /// Ask what a start of Claude Code and of Codex runs now, on the account each one's starts use.
    pub(crate) async fn read_next_starts(&self) {
        let Some((root, _)) = self.relaunch_from.get() else {
            return;
        };
        let environment = crate::start_session::phone_environment();
        for agent in [AgentKind::Claude, AgentKind::Codex] {
            let account = match crate::accounts::AccountEnv::active(&self.store, root, &agent) {
                Ok(account) => account,
                Err(err) => {
                    crate::log_error!("could not read the account to ask on: {err:#}");
                    continue;
                }
            };
            let next = crate::start_session::next_start(
                &self.agents,
                &environment,
                account.as_ref(),
                &agent,
                self.config.agent_bin(&agent),
            )
            .await;
            // One that cannot be asked keeps what it last said.
            if let Some(next) = next {
                self.set_next_start(agent, next).await;
            }
        }
    }

    /// A change of a Claude Code or Codex run's model or effort that is kept as its pick, and its answer: any model
    /// picked while the run's process is older, and any change once it has a pick. `None` for every other, which goes
    /// the agent's own way.
    pub(crate) async fn keep_as_pick(
        &self,
        uid: &str,
        agent: &AgentKind,
        model: Option<&str>,
        effort: Option<&str>,
    ) -> Option<SettingResult> {
        if !matches!(agent, AgentKind::Claude | AgentKind::Codex) {
            return None;
        }
        let refused = |reason: &str| {
            Some(SettingResult::Refused {
                reason: reason.to_string(),
            })
        };
        let kept = self.pick(uid).await;
        let newer = self.newer_models(uid, agent).await;
        if kept.is_none() && (model.is_none() || newer.is_none()) {
            return None;
        }
        if let Err(reason) = crate::claude_host::takes_settings(self, uid).await {
            return refused(reason);
        }
        let models = match newer {
            Some(models) => models,
            None => match self.db.hosted_models(uid.to_string()).await {
                Ok(models) => models.unwrap_or_default(),
                Err(err) => {
                    crate::log_error!("{uid}: could not read its models: {err:#}");
                    return refused("This computer could not read the session.");
                }
            },
        };
        let menu = match agent {
            AgentKind::Codex => crate::codex_host::menus(&models),
            _ => crate::claude_host::menus(&models),
        };
        let name = agent.product_name();
        if model.is_some_and(|model| !menu.models.iter().any(|offered| offered.value == model)) {
            return refused(&format!(
                "{name} doesn’t offer that model in this session; nothing was changed."
            ));
        }
        if effort.is_some_and(|effort| {
            effort != protocol::DEFAULT_EFFORT
                && !menu
                    .models
                    .iter()
                    .any(|offered| offered.efforts.iter().any(|level| level == effort))
        }) {
            return refused(&format!(
                "{name} doesn’t offer that effort in this session; nothing was changed."
            ));
        }
        // A model picked replaces the pick; an effort alone changes the pick's.
        let pick = Pick {
            model: model
                .map(str::to_string)
                .or_else(|| kept.as_ref()?.model.clone()),
            effort: effort
                .map(str::to_string)
                .or_else(|| kept.filter(|_| model.is_none())?.effort),
        };
        match self.db.keep_pick(uid.to_string(), Some(pick)).await {
            Ok(()) => Some(SettingResult::Applied {
                applies: Applies::NextTurn,
            }),
            Err(err) => {
                crate::log_error!("{uid}: could not keep what was picked for it: {err:#}");
                refused("This computer could not keep the change, so nothing was changed.")
            }
        }
    }

    /// The models of the version a start of `agent` runs now, when the run `uid`'s process runs another.
    async fn newer_models(&self, uid: &str, agent: &AgentKind) -> Option<Vec<Value>> {
        let version = self.db.run_version(uid.to_string()).await.ok()??;
        self.next_start(agent)
            .await
            .filter(|next| next.version != version)
            .map(|next| next.models)
    }

    /// End the process of the run `uid`, which has a pick, if it is idle: for the message `sending`, under the run's
    /// move gate, which it holds.
    pub(crate) async fn restart_for_pick(
        self: &Arc<Self>,
        uid: &str,
        sending: &str,
        deadline: tokio::time::Instant,
    ) -> Restart {
        if self.pick(uid).await.is_none() {
            return Restart::No;
        }
        let Ok(Some(row)) = self.db.get_session(uid.to_string()).await else {
            return Restart::No;
        };
        if self.idle_at(&row, sending).await.is_none() {
            return Restart::No;
        }
        match self.stop_marked(uid, deadline).await {
            None => Restart::No,
            Some(true) => Restart::Ready,
            Some(false) => Restart::Ending,
        }
    }
}
