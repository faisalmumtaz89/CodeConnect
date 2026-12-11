import Foundation

#if DEBUG
    extension Fixtures {
        /// `fixtures/wire/acp-mode-switch-wire.json`: what the daemon emits when an ACP run is put in Full Access during a turn and
        /// taken out of it again (`ccd`'s own test writes it, and the iOS tests hold this copy equal to the file).
        static let acpModeSwitchWireJSON = #"""
        {
          "applied_back": {
            "request_id": "mode-2",
            "result": {
              "applies": "now",
              "status": "applied"
            },
            "session_id": "01K1B3XQ8ZC0DE5FGH7JKMNPQR",
            "type": "setting_result"
          },
          "applied_into_full_access": {
            "request_id": "mode-1",
            "result": {
              "applies": "now",
              "status": "applied"
            },
            "session_id": "01K1B3XQ8ZC0DE5FGH7JKMNPQR",
            "type": "setting_result"
          },
          "event_asking_again": {
            "event": {
              "kind": "acp_settings",
              "payload": {
                "mode": "build"
              },
              "seq": 5,
              "session_id": "01K1B3XQ8ZC0DE5FGH7JKMNPQR",
              "session_uid": "01K1B3XQ8ZC0DE5FGH7JKMNPQR",
              "source": "acp",
              "source_event_id": "host-run/settings/7",
              "ts": "2026-11-15T09:00:00.000Z"
            },
            "type": "event"
          },
          "event_full_access": {
            "event": {
              "kind": "acp_settings",
              "payload": {
                "mode": "full-access"
              },
              "seq": 4,
              "session_id": "01K1B3XQ8ZC0DE5FGH7JKMNPQR",
              "session_uid": "01K1B3XQ8ZC0DE5FGH7JKMNPQR",
              "source": "acp",
              "source_event_id": "host-run/settings/5",
              "ts": "2026-11-15T09:00:00.000Z"
            },
            "type": "event"
          },
          "session_asking": {
            "agent": "opencode",
            "blocked_on": [],
            "codex_link": "none",
            "created_at": "2026-11-15T09:00:00.000Z",
            "cwd": "/tmp/cc-rig",
            "effort": {
              "seq": 3,
              "value": "high"
            },
            "last_seq": 3,
            "lifecycle": "live",
            "link": "attached",
            "menus": {
              "models": [
                {
                  "efforts": [
                    "high",
                    "xhigh",
                    "medium",
                    "low"
                  ],
                  "label": "Gemini 4 Neon",
                  "value": "gemini-4-neon"
                },
                {
                  "efforts": [
                    "high",
                    "medium",
                    "low"
                  ],
                  "label": "Gemini 3.8 Flash",
                  "value": "gemini-3.8-flash"
                }
              ],
              "modes": [
                {
                  "label": "build",
                  "value": "build"
                },
                {
                  "label": "plan",
                  "value": "plan"
                },
                {
                  "confirm": true,
                  "label": "Full Access",
                  "value": "full-access"
                }
              ],
              "selected_model": "gemini-4-neon"
            },
            "model": {
              "seq": 3,
              "value": "gemini-4-neon"
            },
            "permission_mode": {
              "seq": 3,
              "value": "build"
            },
            "project_label": "cc-rig",
            "rewind": {
              "available": false
            },
            "session_id": "01K1B3XQ8ZC0DE5FGH7JKMNPQR",
            "session_uid": "01K1B3XQ8ZC0DE5FGH7JKMNPQR",
            "title": "fix the tests",
            "updated_at": "2026-11-15T09:00:00.000Z"
          },
          "session_asking_again": {
            "agent": "opencode",
            "blocked_on": [],
            "codex_link": "none",
            "created_at": "2026-11-15T09:00:00.000Z",
            "cwd": "/tmp/cc-rig",
            "effort": {
              "seq": 3,
              "value": "high"
            },
            "last_seq": 5,
            "lifecycle": "live",
            "link": "attached",
            "menus": {
              "models": [
                {
                  "efforts": [
                    "high",
                    "xhigh",
                    "medium",
                    "low"
                  ],
                  "label": "Gemini 4 Neon",
                  "value": "gemini-4-neon"
                },
                {
                  "efforts": [
                    "high",
                    "medium",
                    "low"
                  ],
                  "label": "Gemini 3.8 Flash",
                  "value": "gemini-3.8-flash"
                }
              ],
              "modes": [
                {
                  "label": "build",
                  "value": "build"
                },
                {
                  "label": "plan",
                  "value": "plan"
                },
                {
                  "confirm": true,
                  "label": "Full Access",
                  "value": "full-access"
                }
              ],
              "selected_model": "gemini-4-neon"
            },
            "model": {
              "seq": 3,
              "value": "gemini-4-neon"
            },
            "permission_mode": {
              "seq": 5,
              "value": "build"
            },
            "project_label": "cc-rig",
            "rewind": {
              "available": false
            },
            "session_id": "01K1B3XQ8ZC0DE5FGH7JKMNPQR",
            "session_uid": "01K1B3XQ8ZC0DE5FGH7JKMNPQR",
            "title": "fix the tests",
            "updated_at": "2026-11-15T09:00:00.000Z"
          },
          "session_full_access": {
            "agent": "opencode",
            "blocked_on": [],
            "codex_link": "none",
            "created_at": "2026-11-15T09:00:00.000Z",
            "cwd": "/tmp/cc-rig",
            "effort": {
              "seq": 3,
              "value": "high"
            },
            "last_seq": 4,
            "lifecycle": "live",
            "link": "attached",
            "menus": {
              "models": [
                {
                  "efforts": [
                    "high",
                    "xhigh",
                    "medium",
                    "low"
                  ],
                  "label": "Gemini 4 Neon",
                  "value": "gemini-4-neon"
                },
                {
                  "efforts": [
                    "high",
                    "medium",
                    "low"
                  ],
                  "label": "Gemini 3.8 Flash",
                  "value": "gemini-3.8-flash"
                }
              ],
              "modes": [
                {
                  "label": "build",
                  "value": "build"
                },
                {
                  "label": "plan",
                  "value": "plan"
                },
                {
                  "confirm": true,
                  "label": "Full Access",
                  "value": "full-access"
                }
              ],
              "selected_model": "gemini-4-neon"
            },
            "model": {
              "seq": 3,
              "value": "gemini-4-neon"
            },
            "permission_mode": {
              "seq": 4,
              "value": "full-access"
            },
            "project_label": "cc-rig",
            "rewind": {
              "available": false
            },
            "session_id": "01K1B3XQ8ZC0DE5FGH7JKMNPQR",
            "session_uid": "01K1B3XQ8ZC0DE5FGH7JKMNPQR",
            "title": "fix the tests",
            "updated_at": "2026-11-15T09:00:00.000Z"
          },
          "set_mode_back_request": {
            "mode": "build",
            "request_id": "mode-2",
            "session_id": "01K1B3XQ8ZC0DE5FGH7JKMNPQR",
            "type": "set_mode"
          },
          "set_mode_into_full_access_request": {
            "confirmed": true,
            "mode": "full-access",
            "request_id": "mode-1",
            "session_id": "01K1B3XQ8ZC0DE5FGH7JKMNPQR",
            "type": "set_mode"
          }
        }
        """#

        /// What the stubbed daemon sends after it answers a switch of an ACP run to `mode` (`-CC_FIXTURE_SETTING`): the event the
        /// host's report of the mode is filed as, which an app subscribed to the run is sent, and the run's summary as the
        /// list the app then asks for carries it, whose `permission_mode` fact is what the apps draw their mode chip from. Both
        /// are the daemon's own frames (`event_full_access`, `session_full_access`) with the run's ids, the next seq and the
        /// mode put in. Nil for a run that is not an ACP agent's.
        static func acpModeReport(of summary: SessionSummary, mode: String) -> (event: Event, summary: SessionSummary)? {
            guard summary.agent.isAcp,
                let wire = try? JSONSerialization.jsonObject(with: Data(acpModeSwitchWireJSON.utf8)) as? [String: Any],
                var event = (wire["event_full_access"] as? [String: Any])?["event"] as? [String: Any],
                var payload = event["payload"] as? [String: Any],
                let held = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(summary)) as? [String: Any]
            else { return nil }
            let seq = summary.lastSeq + 1
            payload["mode"] = mode
            event["payload"] = payload
            event["seq"] = seq
            event["session_uid"] = summary.sessionUID
            event["session_id"] = summary.sessionID
            var listed = held
            listed["permission_mode"] = ["value": mode, "seq": seq]
            listed["last_seq"] = seq
            guard let eventData = try? JSONSerialization.data(withJSONObject: event),
                let listedData = try? JSONSerialization.data(withJSONObject: listed),
                let reported = try? JSONDecoder().decode(Event.self, from: eventData),
                let updated = try? JSONDecoder().decode(SessionSummary.self, from: listedData)
            else { return nil }
            return (reported, updated)
        }
    }
#endif
