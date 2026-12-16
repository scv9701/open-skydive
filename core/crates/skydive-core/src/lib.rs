//! open-skydive agent core.
//!
//! - [`protocol`]: NDJSON bridge messages, `Action`, `Element`
//! - [`config`]: env configuration
//! - [`llm`]: streaming OpenAI / Anthropic client
//! - [`parser`]: incremental action-line parser
//! - [`safety`]: confirm gate
//! - [`agent`]: the pipelined loop, generic over [`agent::Io`] (v0.2, one task at a time)
//! - [`live`]: live mode (v0.3): one persistent, append-only session
//! - [`sim`]: simulated Notes desktop
//! - [`stdio`]: real bridge over stdin/stdout

pub mod agent;
pub mod config;
pub mod live;
pub mod llm;
pub mod parser;
pub mod prompt;
pub mod protocol;
pub mod safety;
pub mod sim;
pub mod stdio;

pub use agent::{Agent, Io, RunOutcome};
pub use live::LiveAgent;
pub use config::{ApiMode, Config};
pub use llm::LlmClient;
pub use protocol::{Action, ActionKind, CoreMsg, Element, HostMsg};
