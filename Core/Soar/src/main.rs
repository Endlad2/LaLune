// SPDX-License-Identifier: Apache-2.0

use lalune_soar::{Config, Server};
use std::{io::Write, net::SocketAddr};

const USAGE: &str = "lalune-soar --zone ZONE --pubkey BASE64 --resolver IP[:PORT] [--resolver …] --listen 127.0.0.1:PORT";

fn parse() -> Option<(Config, u16)> {
    let mut config = Config {
        zone: String::new(),
        pubkey: String::new(),
        resolvers: Vec::new(),
    };
    let mut port = None;
    let mut args = std::env::args().skip(1);
    while let Some(flag) = args.next() {
        let value = args.next()?;
        match flag.as_str() {
            "--zone" => config.zone = value,
            "--pubkey" => config.pubkey = value,
            "--resolver" => config.resolvers.push(value),
            "--listen" => {
                let address: SocketAddr = value.parse().ok()?;
                if address.ip() != std::net::Ipv4Addr::LOCALHOST {
                    return None;
                }
                port = Some(address.port());
            }
            _ => return None,
        }
    }
    Some((config, port?))
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    if std::env::args().len() == 2 && std::env::args().nth(1).as_deref() == Some("--help") {
        println!("{USAGE}");
        return;
    }
    let Some((config, port)) = parse() else {
        eprintln!("{USAGE}");
        std::process::exit(2);
    };
    if let Err(error) = run(config, port).await {
        // Do not log the key, resolver addresses, or connection targets.
        eprintln!(
            "lalune-soar: startup or listener failure ({:?})",
            error.kind()
        );
        std::process::exit(1);
    }
}

async fn run(config: Config, port: u16) -> std::io::Result<()> {
    let server = Server::bind(config, port).await?;
    println!("SOAR_READY 127.0.0.1:{}", server.port()?);
    std::io::stdout().flush()?;
    tokio::select! { result = server.serve() => result, result = tokio::signal::ctrl_c() => result }
}
