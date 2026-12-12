use std::{
    env, fs,
    io::{self, Read, Write},
    path::PathBuf,
    process::{Command, Stdio},
};

use anyhow::{bail, ensure, Context, Result};
use ring::rand::{SecureRandom, SystemRandom};
use serde::Deserialize;

const SCRIPT: &str = include_str!("../../../Frontend/auth/deploy_panel.sh");

#[derive(Deserialize)]
struct Request {
    host: String,
    port: u16,
    user: String,
    host_key: String,
    password: Option<String>,
    private_key: Option<String>,
    panel_port: u16,
    panel_token: String,
    panel_url: String,
    panel_image: String,
}

struct Temp(PathBuf);
impl Drop for Temp {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn temp() -> Result<Temp> {
    let mut random = [0; 16];
    SystemRandom::new()
        .fill(&mut random)
        .map_err(|_| anyhow::anyhow!("System RNG failed"))?;
    let path = env::temp_dir().join(format!("lalune-deploy-{}", hex::encode(random)));
    let mut builder = fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.create(&path)?;
    Ok(Temp(path))
}

fn quote(value: &str) -> String {
    format!("'{}'", value.replace('\'', "'\\''"))
}

fn script(req: &Request) -> Result<String> {
    ensure!(req.panel_port != 0, "Invalid panel port");
    ensure!(
        req.panel_token.len() >= 24
            && req.panel_token.len() <= 128
            && req
                .panel_token
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-')),
        "Invalid panel token"
    );
    ensure!(
        !req.panel_image.is_empty()
            && req.panel_image.len() <= 255
            && req.panel_image.as_bytes()[0].is_ascii_alphanumeric()
            && req
                .panel_image
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"-_.:/@".contains(&c)),
        "Invalid Docker image"
    );
    ensure!(
        req.panel_url.is_empty()
            || (req.panel_url.starts_with("https://")
                && req.panel_url.bytes().all(|c| c.is_ascii_graphic())),
        "Panel URL must use HTTPS"
    );
    Ok(format!(
        "panel_port={}\npanel_token={}\npanel_image={}\npanel_url={}\n{SCRIPT}\n# LALUNE_DEPLOY_EOF\n",
        req.panel_port,
        quote(&req.panel_token),
        quote(&req.panel_image),
        quote(&req.panel_url)
    ))
}

fn deploy(req: Request) -> Result<()> {
    ensure!(
        req.port != 0
            && !req.host.is_empty()
            && !req.host.starts_with('-')
            && req
                .host
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b".:-".contains(&c)),
        "Invalid SSH host or port"
    );
    ensure!(
        !req.user.is_empty()
            && !req.user.starts_with('-')
            && req
                .user
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"_.-".contains(&c)),
        "Invalid SSH login"
    );
    let host_fields: Vec<_> = req.host_key.split_whitespace().collect();
    ensure!(
        host_fields.len() == 2
            && (host_fields[0].starts_with("ssh-") || host_fields[0].starts_with("ecdsa-"))
            && host_fields[0]
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || c == b'-')
            && host_fields[1]
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"+/=".contains(&c)),
        "Expected a server SSH public key"
    );
    let payload = script(&req)?;
    ensure!(
        req.password.as_ref().is_some_and(|s| !s.is_empty())
            || req.private_key.as_ref().is_some_and(|s| !s.is_empty()),
        "SSH password or private key required"
    );
    let dir = temp()?;
    let known_hosts = dir.0.join("known_hosts");
    fs::write(
        &known_hosts,
        format!(
            "lalune-panel-deploy {} {}\n",
            host_fields[0], host_fields[1]
        ),
    )?;
    let mut ssh = Command::new("ssh");
    ssh.args([
        "-T",
        "-F",
        "none",
        "-o",
        "StrictHostKeyChecking=yes",
        "-o",
        "GlobalKnownHostsFile=none",
        "-o",
        "HostKeyAlias=lalune-panel-deploy",
        "-o",
        "ConnectTimeout=15",
        "-o",
        "ServerAliveInterval=20",
        "-o",
        "ServerAliveCountMax=3",
        "-o",
        "NumberOfPasswordPrompts=1",
        "-o",
        "IdentitiesOnly=yes",
    ]);
    ssh.arg("-o")
        .arg(format!("UserKnownHostsFile=\"{}\"", known_hosts.display()));
    if let Some(key) = req.private_key.as_ref() {
        let path = dir.0.join("identity");
        let mut options = fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options.open(&path)?;
        writeln!(file, "{}", key.trim_end())?;
        ssh.arg("-i")
            .arg(path)
            .args(["-o", "PreferredAuthentications=publickey"]);
    } else {
        ssh.args([
            "-o",
            "PreferredAuthentications=password,keyboard-interactive",
        ]);
    }
    if let Some(password) = req.password {
        ssh.env("SSH_ASKPASS", env::current_exe()?)
            .env("SSH_ASKPASS_REQUIRE", "force")
            .env("LALUNE_DEPLOY_ASKPASS", password)
            .env("DISPLAY", "lalune-deploy");
    } else {
        ssh.args(["-o", "BatchMode=yes"]);
    }
    // A fixed remote command reads the entire script before executing it.
    let mut remote = ssh.args(["-p", &req.port.to_string(), "-l", &req.user, "--", &req.host, r#"umask 077; p=$(mktemp) || exit 1; trap 'rm -f -- "$p"' EXIT; cat >"$p" && tail -n 1 "$p" | grep -qx '# LALUNE_DEPLOY_EOF' && sh "$p""#])
        .stdin(Stdio::piped()).spawn().context("Cannot start OpenSSH client")?;
    let sent = remote
        .stdin
        .take()
        .context("Missing OpenSSH stdin")?
        .write_all(payload.as_bytes());
    let status = remote.wait()?;
    ensure!(
        status.success(),
        "SSH / Docker deployment failed ({status})"
    );
    sent?;
    Ok(())
}

fn main() -> Result<()> {
    if let Ok(password) = env::var("LALUNE_DEPLOY_ASKPASS") {
        println!("{password}");
        return Ok(());
    }
    let mut input = Vec::new();
    io::stdin().take(128 * 1024 + 1).read_to_end(&mut input)?;
    if input.len() > 128 * 1024 {
        bail!("Deployment request too large");
    }
    deploy(serde_json::from_slice(&input).context("Invalid deployment request")?)
}
