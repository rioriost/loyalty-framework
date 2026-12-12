use loyalty_core::{evaluate_trace, TraceInput};
use std::env;
use std::fs;
use std::io::{self, BufRead, Read, Write};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<String> = env::args().collect();
    let mut input_path: Option<String> = None;
    let mut batch_jsonl = false;

    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--version" | "-v" => {
                println!("core-oracle {} (rust)", env!("CARGO_PKG_VERSION"));
                return Ok(());
            }
            "--batch-jsonl" => {
                batch_jsonl = true;
                i += 1;
            }
            "--input" | "-i" => {
                if i + 1 < args.len() {
                    input_path = Some(args[i + 1].clone());
                    i += 2;
                } else {
                    return Err("Missing value for --input".into());
                }
            }
            other if !other.starts_with('-') && input_path.is_none() => {
                input_path = Some(other.to_string());
                i += 1;
            }
            _ => {
                i += 1;
            }
        }
    }

    if batch_jsonl {
        let stdout = io::stdout();
        let mut out_lock = io::BufWriter::new(stdout.lock());
        if let Some(path) = input_path {
            let content = fs::read_to_string(path)?;
            for line in content.lines() {
                let trimmed = line.trim();
                if trimmed.is_empty() {
                    continue;
                }
                let trace_input: TraceInput = serde_json::from_str(trimmed)?;
                let trace_output = evaluate_trace(&trace_input);
                serde_json::to_writer(&mut out_lock, &trace_output)?;
                writeln!(out_lock)?;
            }
            out_lock.flush()?;
        } else {
            let stdin = io::stdin();
            for line_res in stdin.lock().lines() {
                let line = line_res?;
                let trimmed = line.trim();
                if trimmed.is_empty() {
                    continue;
                }
                let trace_input: TraceInput = serde_json::from_str(trimmed)?;
                let trace_output = evaluate_trace(&trace_input);
                serde_json::to_writer(&mut out_lock, &trace_output)?;
                writeln!(out_lock)?;
                out_lock.flush()?;
            }
        }
        return Ok(());
    }

    let raw_json = if let Some(path) = input_path {
        fs::read_to_string(path)?
    } else {
        let mut buf = String::new();
        io::stdin().read_to_string(&mut buf)?;
        buf
    };

    let trace_input: TraceInput = serde_json::from_str(&raw_json)?;
    let trace_output = evaluate_trace(&trace_input);
    let out_json = serde_json::to_string_pretty(&trace_output)?;
    println!("{out_json}");
    Ok(())
}
