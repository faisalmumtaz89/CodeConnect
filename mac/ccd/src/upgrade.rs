//! **A run on an older Claude Code or Codex than a start would now run.** A process offers the models its version
//! knows, so while one does, the session's list shows the newer version's and a model picked from it is kept as the
//! run's pick, sent to the process too when it takes it. One it does not take is kept only while the run can start
//! again, so what the list shows as chosen is what the next message uses. The next message that finds the run idle ends
//! its process as the idle stop does and starts it again, on the newer version, with the pick; any other relaunch takes
//! the pick too.

use std::collections::HashMap;
use std::ffi::OsString;
use std::sync::Arc;

use protocol::agent::AgentKind;
use protocol::build_identity::parse_version;
use protocol::event::Lifecycle;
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
    /// Whether the run's process took it: it runs on it, and the next version is started with it too.
    pub(crate) sent: bool,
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

/// Whether `value` names the same model in both lists: the same name and, for Claude Code, whose values are aliases,
/// the same model it says the value runs.
fn same_model(agent: &AgentKind, own: Vec<Value>, newer: &[Value], value: &str) -> bool {
    let entry = |models: &[Value]| {
        let menu = match agent {
            AgentKind::Codex => crate::codex_host::menus(models),
            _ => crate::claude_host::menus(models),
        };
        let found = menu.models.into_iter().find(|model| model.value == value);
        found.map(|model| (model.label, model.resolved_model))
    };
    entry(&own).is_some_and(|own| {
        (*agent == AgentKind::Codex || own.1.is_some()) && entry(newer) == Some(own)
    })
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

    /// Ask what a start of Claude Code and of Codex runs now, on the account each one's starts use: of an agent with a
    /// run that can go on and is recorded on another version than the one a start runs, and of no other, so that
    /// otherwise nothing is started but the once-per-file `--version` of the program a start runs.
    pub(crate) async fn read_next_starts(
        &self,
        environment: &HashMap<OsString, OsString>,
        login_path: Option<&str>,
    ) {
        let Some((root, _)) = self.relaunch_from.get() else {
            return;
        };
        for agent in [AgentKind::Claude, AgentKind::Codex] {
            if !self
                .another_version_goes_on(&agent, environment, login_path)
                .await
            {
                self.forget_next_start(&agent).await;
                continue;
            }
            let account = match crate::accounts::AccountEnv::active(&self.store, root, &agent) {
                Ok(account) => account,
                Err(err) => {
                    crate::log_error!("could not read the account to ask on: {err:#}");
                    continue;
                }
            };
            let next = crate::start_session::next_start(
                &self.agents,
                environment,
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

    /// Whether a run of `agent` that can go on, live or ended and relaunchable, is recorded on another version than
    /// the program a start runs now.
    async fn another_version_goes_on(
        &self,
        agent: &AgentKind,
        environment: &HashMap<OsString, OsString>,
        login_path: Option<&str>,
    ) -> bool {
        let mut versions = Vec::new();
        for (uid, version, _) in self.db.run_picks().await.unwrap_or_default() {
            let Some(version) = version.as_deref().and_then(parse_version) else {
                continue;
            };
            let Ok(Some(row)) = self.db.get_session(uid.clone()).await else {
                continue;
            };
            let ended = matches!(row.lifecycle, Lifecycle::Exited | Lifecycle::Failed);
            if row.agent == *agent && (!ended || self.db.relaunchable(uid).await.unwrap_or(false)) {
                versions.push(version);
            }
        }
        if versions.is_empty() {
            return false;
        }
        let configured = self.config.agent_bin(agent);
        let program = match agent {
            AgentKind::Codex => {
                crate::start_session::codex_path_in(environment, configured, login_path)
            }
            _ => crate::start_session::claude_path_in(environment, configured, login_path),
        };
        program
            .and_then(|program| crate::agent_copies::own_version(environment, login_path, &program))
            .is_some_and(|now| versions.iter().any(|version| *version != now))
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
        let models = match &newer {
            Some(models) => models.clone(),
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
        let mut pick = Pick {
            model: model
                .map(str::to_string)
                .or_else(|| kept.as_ref()?.model.clone()),
            effort: effort
                .map(str::to_string)
                .or_else(|| kept.filter(|_| model.is_none())?.effort),
            sent: false,
        };
        // A process that takes the pick takes it at once, as a current one does; any other has it once it has started
        // again.
        let live = crate::claude_host::takes_settings(self, uid).await == Ok(true);
        let mut told = SettingResult::Applied {
            applies: Applies::NextTurn,
        };
        if live {
            let setting = crate::claude_host::Setting::Model {
                model: pick.model.clone(),
                effort: pick.effort.clone(),
            };
            // A value the newer version gives to another model than the process does is one the process does not take.
            let takes = match (&pick.model, &newer) {
                (Some(model), Some(_)) => {
                    let own = self.db.hosted_models(uid.to_string()).await;
                    same_model(
                        agent,
                        own.ok().flatten().unwrap_or_default(),
                        &models,
                        model,
                    )
                }
                _ => true,
            };
            let answer = if !takes {
                SettingResult::Refused {
                    reason: String::new(),
                }
            } else if *agent == AgentKind::Codex {
                let commands = self.codex_commands(uid).await;
                crate::codex_host::set_setting(self, uid, setting, commands).await
            } else {
                crate::claude_host::set_setting(self, uid, setting).await
            };
            match answer {
                SettingResult::Refused { .. } if self.stays(uid, "").await => {
                    return refused(&format!(
                        "This session can’t start again on the newer {name} while something it started is still \
                         going (a command or server, a timer, a subagent or another session) or a terminal is open \
                         in it. Pick it again once that is over; nothing was changed."
                    ));
                }
                SettingResult::Refused { .. } => {}
                answer => {
                    pick.sent = matches!(answer, SettingResult::Applied { .. });
                    told = answer;
                }
            }
        }
        match self.db.keep_pick(uid.to_string(), Some(pick)).await {
            Ok(()) => Some(told),
            Err(err) => {
                crate::log_error!("{uid}: could not keep what was picked for it: {err:#}");
                refused("This computer could not keep the change, so nothing was changed.")
            }
        }
    }

    /// Whether something that outlasts a turn in progress keeps the run `uid` from starting again: something it
    /// started is at work, or, with no turn running, anything that keeps the idle stop off it.
    async fn stays(&self, uid: &str, sending: &str) -> bool {
        if self.db.at_work(uid.to_string()).await.unwrap_or(false) {
            return true;
        }
        let Ok(Some(row)) = self.db.get_session(uid.to_string()).await else {
            return false;
        };
        self.has_host_link(uid).await
            && !self.replaying(uid).await
            && !self.may_be_working(&row).await
            && self.idle_at(&row, sending).await.is_none()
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
    /// move gate, which it holds. A pick its process did not take is dropped when something keeps the run from starting
    /// again, so the list no longer shows it as chosen.
    pub(crate) async fn restart_for_pick(
        self: &Arc<Self>,
        uid: &str,
        sending: &str,
        deadline: tokio::time::Instant,
    ) -> Restart {
        let Some(pick) = self.pick(uid).await else {
            return Restart::No;
        };
        let Ok(Some(row)) = self.db.get_session(uid.to_string()).await else {
            return Restart::No;
        };
        if self.idle_at(&row, sending).await.is_none() {
            if !pick.sent && self.stays(uid, sending).await {
                self.pick_taken(uid).await;
            }
            return Restart::No;
        }
        match self.stop_marked(uid, deadline).await {
            None => Restart::No,
            Some(true) => Restart::Ready,
            Some(false) => Restart::Ending,
        }
    }
}
