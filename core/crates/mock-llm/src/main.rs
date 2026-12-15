use std::time::Duration;

use clap::Parser;
use mock_llm::MockConfig;

/// Deterministic OpenAI/Anthropic-compatible streaming LLM stub for open-skydive.
#[derive(Parser, Debug)]
#[command(version)]
struct Args {
    /// Port to listen on.
    #[arg(long, default_value_t = 30590)]
    port: u16,
    /// Address to bind.
    #[arg(long, default_value = "127.0.0.1")]
    host: String,
    /// Delay between SSE chunks in milliseconds.
    #[arg(long, default_value_t = 15)]
    chunk_delay_ms: u64,
    /// Model id reported by /v1/models.
    #[arg(long, default_value = "qwen4-35b-a3b")]
    model: String,
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> anyhow::Result<()> {
    let args = Args::parse();
    let api_key = std::env::var("MOCK_LLM_API_KEY")
        .ok()
        .filter(|k| !k.is_empty());
    let cfg = MockConfig {
        model: args.model,
        api_key,
        chunk_delay: Duration::from_millis(args.chunk_delay_ms),
        verbose: true,
    };
    let listener = tokio::net::TcpListener::bind((args.host.as_str(), args.port)).await?;
    eprintln!(
        "[mock-llm] listening on http://{}/v1 (auth {})",
        listener.local_addr()?,
        if cfg.api_key.is_some() {
            "required"
        } else {
            "off"
        }
    );
    mock_llm::serve(listener, cfg).await?;
    Ok(())
}
