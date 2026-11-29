use std::ffi::OsString;
use std::io::{self, Read, Write};
use std::net::SocketAddr;
use std::path::PathBuf;
use std::process::ExitCode;

use fqapi_core::dispatch::ACCOUNT_REQUEST_BODY_LIMIT;
use fqapi_core::service::{serve, PluginStore};
use serde_json::Value;

const USAGE: &str = "\
Usage: fqapi_server --plugin-dir DIR --storage-key-file PATH [--listen IP:PORT]
       fqapi_server --plugin-dir DIR --storage-key-file PATH COMMAND
Commands: plugin-list | plugin-inspect ZIP | plugin-install ZIP [PREVIOUS_PUBLISHER]
          plugin-remove SOURCE | plugin-post SOURCE PATH[?QUERY] [--body-stdin]";

enum Command {
    Serve,
    List,
    Inspect(PathBuf),
    Install(PathBuf, Option<String>),
    Remove(String),
    Post {
        source: String,
        target: String,
        read_body: bool,
    },
}

struct Options {
    dir: PathBuf,
    key_path: PathBuf,
    listen: SocketAddr,
    command: Command,
}

#[tokio::main]
async fn main() -> ExitCode {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    if args == ["--help"] || args == ["-h"] {
        println!("{USAGE}");
        return ExitCode::SUCCESS;
    }
    let options = match parse_args(args.into_iter()) {
        Ok(options) => options,
        Err(error) => {
            eprintln!("fqapi_server: {error}");
            eprintln!("{USAGE}");
            return ExitCode::from(2);
        }
    };
    match run(options).await {
        Ok(code) => code,
        Err(error) => {
            eprintln!("fqapi_server: {error}");
            ExitCode::FAILURE
        }
    }
}

async fn run(options: Options) -> Result<ExitCode, String> {
    if !options.listen.ip().is_loopback() {
        return Err("--listen must be a loopback address".into());
    }
    let plugins = PluginStore::open(&options.dir, &options.key_path)?;
    if matches!(options.command, Command::Serve) {
        let listener = tokio::net::TcpListener::bind(options.listen)
            .await
            .map_err(|error| format!("listen {}: {error}", options.listen))?;
        let address = listener.local_addr().map_err(|error| error.to_string())?;
        eprintln!("fqapi_server listening on {address}");
        serve(listener, plugins).await?;
        return Ok(ExitCode::SUCCESS);
    }
    tokio::task::spawn_blocking(move || manage(plugins, options.command))
        .await
        .map_err(|_| "plugin command failed")?
}

fn manage(plugins: PluginStore, command: Command) -> Result<ExitCode, String> {
    let result = match command {
        Command::Serve => unreachable!(),
        Command::List => plugins.list(),
        Command::Inspect(zip) => plugins.inspect(&zip),
        Command::Install(zip, previous) => plugins.install(&zip, previous.as_deref()),
        Command::Remove(source) => plugins.remove(&source),
        Command::Post {
            source,
            target,
            read_body,
        } => {
            let mut body = zeroize::Zeroizing::new(Vec::new());
            if read_body {
                io::stdin()
                    .take(ACCOUNT_REQUEST_BODY_LIMIT as u64 + 1)
                    .read_to_end(&mut body)
                    .map_err(|error| format!("read plugin request: {error}"))?;
                if body.len() > ACCOUNT_REQUEST_BODY_LIMIT {
                    return Err("plugin request body exceeds the size limit".into());
                }
            }
            let (status, response) = plugins.post(&source, &target, &body)?;
            let mut stdout = io::stdout().lock();
            stdout
                .write_all(&response)
                .and_then(|()| stdout.write_all(b"\n"))
                .map_err(|error| format!("write plugin response: {error}"))?;
            if !(200..300).contains(&status) {
                eprintln!("fqapi_server: plugin returned HTTP {status}");
                return Ok(ExitCode::FAILURE);
            }
            return Ok(ExitCode::SUCCESS);
        }
    }?;
    print_json(result)?;
    Ok(ExitCode::SUCCESS)
}

fn print_json(value: Value) -> Result<(), String> {
    let mut stdout = io::stdout().lock();
    serde_json::to_writer_pretty(&mut stdout, &value).map_err(|error| error.to_string())?;
    stdout.write_all(b"\n").map_err(|error| error.to_string())
}

fn parse_args(mut args: impl Iterator<Item = OsString>) -> Result<Options, String> {
    let mut dir = None;
    let mut key_path = None;
    let mut listen = SocketAddr::from(([127, 0, 0, 1], 18081));
    let mut command = Command::Serve;

    while let Some(arg) = args.next() {
        let arg = arg.to_str().ok_or("argument is not valid UTF-8")?;
        let (name, inline) = arg
            .split_once('=')
            .map_or((arg, None), |(key, value)| (key, Some(value)));
        let value = |args: &mut _| next_value(args, inline, name);
        match name {
            "--plugin-dir" => dir = Some(PathBuf::from(value(&mut args)?)),
            "--storage-key-file" => key_path = Some(PathBuf::from(value(&mut args)?)),
            "--listen" => {
                listen = to_text(value(&mut args)?)?
                    .parse()
                    .map_err(|_| "invalid --listen address")?;
            }
            "plugin-list" if inline.is_none() => {
                command = Command::List;
                break;
            }
            "plugin-inspect" if inline.is_none() => {
                command = Command::Inspect(PathBuf::from(value(&mut args)?));
                break;
            }
            "plugin-install" if inline.is_none() => {
                command = Command::Install(
                    PathBuf::from(value(&mut args)?),
                    args.next().map(to_text).transpose()?,
                );
                break;
            }
            "plugin-remove" if inline.is_none() => {
                command = Command::Remove(to_text(value(&mut args)?)?);
                break;
            }
            "plugin-post" if inline.is_none() => {
                let source = to_text(value(&mut args)?)?;
                let target = to_text(value(&mut args)?)?;
                let read_body = match args.next().as_deref() {
                    None => false,
                    Some(flag) if flag == "--body-stdin" => true,
                    Some(_) => return Err("expected --body-stdin".into()),
                };
                command = Command::Post {
                    source,
                    target,
                    read_body,
                };
                break;
            }
            _ => return Err(format!("unknown argument: {name}")),
        }
    }

    if args.next().is_some() {
        return Err("unexpected command argument".into());
    }
    Ok(Options {
        dir: dir.ok_or("missing required --plugin-dir DIR")?,
        key_path: key_path.ok_or("missing required --storage-key-file PATH")?,
        listen,
        command,
    })
}

fn to_text(value: OsString) -> Result<String, String> {
    value
        .into_string()
        .map_err(|_| "argument is not valid UTF-8".into())
}

fn next_value(
    args: &mut impl Iterator<Item = OsString>,
    inline: Option<&str>,
    flag: &str,
) -> Result<OsString, String> {
    inline
        .map(OsString::from)
        .or_else(|| args.next())
        .filter(|value| !value.is_empty())
        .ok_or_else(|| format!("{flag} requires a value"))
}
