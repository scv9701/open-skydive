//! `skydive-agent`: stdio NDJSON bridge for the Swift host (default), or a
//! self-contained run against the simulated desktop (`--sim --task ...`).

use clap::Parser;
use skydive_core::protocol::{CoreMsg, HostMsg, LogLevel};
use skydive_core::sim::SimIo;
use skydive_core::stdio::StdioIo;
use skydive_core::{Agent, Config, Io, LlmClient, RunOutcome};

#[derive(Parser, Debug)]
#[command(
    version,
    about = "open-skydive agent core (stdio NDJSON bridge; see docs/PROTOCOL.md)"
)]
struct Args {
    /// Run against the built-in simulated Notes desktop instead of stdio.
    #[arg(long)]
    sim: bool,
    /// Task to run (required with --sim).
    #[arg(long, requires = "sim")]
    task: Option<String>,
    /// --sim: answer confirm_request with approved=false (default: approve).
    #[arg(long, requires = "sim")]
    deny: bool,
    /// --sim: inject an `interrupt` with this text...
    #[arg(long, requires = "sim")]
    interrupt: Option<String>,
    /// --sim: ...right after this many actions were executed.
    #[arg(long, default_value_t = 1, requires = "interrupt")]
    interrupt_after: usize,
}

fn main() -> std::process::ExitCode {
    let args = Args::parse();
    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .expect("tokio runtime");
    let res = rt.block_on(async {
        if args.sim {
            run_sim(args).await
        } else {
            run_bridge().await
        }
    });
    // The stdin reader sits in a blocking read; don't wait for it on exit.
    rt.shutdown_background();
    match res {
        Ok(true) => std::process::ExitCode::SUCCESS,
        Ok(false) => std::process::ExitCode::from(1),
        Err(e) => {
            eprintln!("[skydive-agent] fatal: {e:#}");
            std::process::ExitCode::from(2)
        }
    }
}

fn make_agent() -> anyhow::Result<Agent> {
    let cfg = Config::from_env()?;
    eprintln!(
        "[skydive-agent] model={} api={:?} base_url={} effort={:?} key={}",
        cfg.model,
        cfg.api,
        cfg.base_url,
        cfg.reasoning_effort,
        if cfg.api_key.is_some() {
            "set"
        } else {
            "unset"
        }
    );
    Ok(Agent::new(LlmClient::new(cfg)?))
}

async fn run_bridge() -> anyhow::Result<bool> {
    let mut io = StdioIo::new();
    let agent = match make_agent() {
        Ok(a) => a,
        Err(e) => {
            io.send(CoreMsg::Error {
                message: format!("config error: {e:#}"),
            })
            .await?;
            return Err(e);
        }
    };
    let cfg = agent.llm().config();
    io.send(CoreMsg::Ready {
        model: cfg.model.clone(),
        base_url: cfg.base_url.clone(),
    })
    .await?;
    loop {
        match io.recv().await {
            None | Some(HostMsg::Shutdown) => {
                eprintln!("[skydive-agent] shutdown");
                return Ok(true);
            }
            Some(HostMsg::Start { task }) => {
                eprintln!("[skydive-agent] start: {task}");
                match agent.run_task(&mut io, &task).await? {
                    RunOutcome::Shutdown => return Ok(true),
                    RunOutcome::Finished { ok, summary, steps } => {
                        eprintln!("[skydive-agent] finished ok={ok} steps={steps}: {summary}")
                    }
                }
            }
            Some(other) => {
                io.send(CoreMsg::log(
                    LogLevel::Debug,
                    format!("no task running; ignored {other:?}"),
                ))
                .await?;
            }
        }
    }
}

async fn run_sim(args: Args) -> anyhow::Result<bool> {
    let Some(task) = args.task else {
        anyhow::bail!("--sim requires --task \"...\"");
    };
    let agent = make_agent()?;
    let mut io = SimIo::new(!args.deny);
    io.echo = true;
    io.interrupt_after = args.interrupt.map(|t| (args.interrupt_after, t));
    let cfg = agent.llm().config();
    io.send(CoreMsg::Ready {
        model: cfg.model.clone(),
        base_url: cfg.base_url.clone(),
    })
    .await?;
    let outcome = agent.run_task(&mut io, &task).await?;

    eprintln!("---- open-skydive sim summary ----");
    eprintln!("task:    {task}");
    for e in &io.events {
        if let CoreMsg::Metrics {
            step,
            ttft_ms,
            first_action_ms,
            total_ms,
            actions,
        } = e
        {
            let fa = first_action_ms
                .map(|v| format!("{v} ms"))
                .unwrap_or_else(|| "-".into());
            eprintln!(
                "step {step}: ttft {ttft_ms} ms, first action {fa}, total {total_ms} ms, {actions} action(s)"
            );
        }
    }
    let confirms = io
        .events
        .iter()
        .filter(|e| matches!(e, CoreMsg::ConfirmRequest { .. }))
        .count();
    eprintln!("confirm requests: {confirms}");
    eprintln!(
        "note text: {:?}  status: {}",
        io.desktop.text, io.desktop.status
    );
    Ok(match outcome {
        RunOutcome::Finished { ok, summary, steps } => {
            eprintln!("finished: ok={ok} steps={steps} summary={summary}");
            ok
        }
        RunOutcome::Shutdown => false,
    })
}
