// SPDX-License-Identifier: Apache-2.0
use lalune_dns::{start, Config};
use std::io::{self, Write};

#[tokio::main]
async fn main() -> io::Result<()> {
    let args: Vec<_> = std::env::args().skip(1).collect();
    if args.iter().any(|arg| arg == "--help" || arg == "-h") {
        println!("lalune-dns --mode auto|doq|doh|dot|dns --port 15353 [--doq IP[:port],tls-name] [--doh IP[:port],tls-name[,/dns-query]] [--dot IP[:port],tls-name] [--dns IP[:port]] [--timeout-ms 3000] [--probe-name example.com.]");
        return Ok(());
    }
    let mut resolver = start(Config::from_args(args)?).await?;
    println!("READY {} {}", resolver.mode, resolver.addr);
    io::stdout().flush()?;
    resolver.wait().await
}
