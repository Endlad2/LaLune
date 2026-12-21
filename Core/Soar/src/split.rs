// SPDX-License-Identifier: Apache-2.0
//! Flow policy for iOS's virtual-DNS Soar bridge. Never classify by a
//! synthetic address: SOCKS provides the hostname; any DNS lookup is pinned
//! to the chosen IPv4 when the connection is opened.
use super::{invalid, valid_name};
use hickory_proto::{
    op::{Message, MessageType, OpCode, Query, ResponseCode},
    rr::{DNSClass, Name, RData, RecordType},
};
use serde::Deserialize;
use std::{
    io,
    net::{Ipv4Addr, SocketAddrV4},
};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RawPolicy {
    allowlist: bool,
    domains: Vec<String>,
    cidrs: Vec<String>,
    resolver: Ipv4Addr,
    password: String,
}

struct Cidr {
    network: u32,
    mask: u32,
}

impl Cidr {
    fn parse(value: &str) -> Option<Self> {
        let (addr, prefix) = value.split_once('/')?;
        let addr = u32::from(addr.parse::<Ipv4Addr>().ok()?);
        let prefix: u32 = prefix.parse().ok()?;
        if prefix > 32 {
            return None;
        }
        let mask = if prefix == 0 {
            0
        } else {
            u32::MAX << (32 - prefix)
        };
        Some(Self {
            network: addr & mask,
            mask,
        })
    }

    fn includes(&self, addr: Ipv4Addr) -> bool {
        u32::from(addr) & self.mask == self.network
    }
}

pub(super) struct Policy {
    allowlist: bool,
    domains: Vec<String>,
    cidrs: Vec<Cidr>,
    pub(super) resolver: Ipv4Addr,
    pub(super) password: String,
}

impl Policy {
    pub(super) fn from_json(json: &str) -> io::Result<Self> {
        if json.len() > 80 * 1024 {
            return Err(invalid("Soar routing policy is too large"));
        }
        let raw: RawPolicy = serde_json::from_str(json)?;
        if raw.domains.len() > 256
            || raw.cidrs.len() > 256
            || (raw.domains.is_empty() && raw.cidrs.is_empty())
            || !forwardable(raw.resolver)
            || raw.password.len() != 36
            || !raw
                .password
                .bytes()
                .all(|b| b.is_ascii_hexdigit() || b == b'-')
        {
            return Err(invalid("invalid Soar routing policy"));
        }
        let domains = raw
            .domains
            .into_iter()
            .map(|name| {
                if valid_name(&name) {
                    Ok(name.trim_end_matches('.').to_ascii_lowercase())
                } else {
                    Err(invalid("invalid Soar domain rule"))
                }
            })
            .collect::<io::Result<Vec<_>>>()?;
        let cidrs = raw
            .cidrs
            .iter()
            .map(|r| Cidr::parse(r).ok_or_else(|| invalid("invalid Soar CIDR rule")))
            .collect::<io::Result<Vec<_>>>()?;
        Ok(Self {
            allowlist: raw.allowlist,
            domains,
            cidrs,
            resolver: raw.resolver,
            password: raw.password,
        })
    }

    pub(super) fn use_tunnel(&self, host: &str, address: SocketAddrV4) -> bool {
        // Resolver queries are always kept inside Soar.
        if address.ip() == &self.resolver && address.port() == 53 {
            return true;
        }
        let domain = host.trim_end_matches('.').to_ascii_lowercase();
        let host_rule = self.domains.iter().any(|suffix| {
            domain == *suffix
                || domain
                    .strip_suffix(suffix)
                    .is_some_and(|p| p.ends_with('.'))
        });
        let ip_rule = self.cidrs.iter().any(|net| net.includes(*address.ip()));
        if self.allowlist {
            host_rule || ip_rule
        } else {
            !(host_rule || ip_rule)
        }
    }
}

// Don't turn the packet adapter into an access path to services bound to the
// phone, its LAN, or the synthetic pool. LAN routing is owned by iOS itself.
pub(super) fn forwardable(addr: Ipv4Addr) -> bool {
    let b = addr.octets();
    b[0] != 0
        && b[0] < 224
        && !addr.is_loopback()
        && !addr.is_link_local()
        && !addr.is_private()
        && !(b[0] == 100 && (64..=127).contains(&b[1]))
        && !(b[0] == 198 && (18..=19).contains(&b[1]))
}

pub(super) async fn lookup_v4<S: AsyncRead + AsyncWrite + Unpin>(
    stream: &mut S,
    host: &str,
) -> io::Result<Vec<Ipv4Addr>> {
    let name = Name::from_ascii(format!("{}.", host.trim_end_matches('.')))
        .map_err(|_| invalid("invalid Soar DNS name"))?;
    // One query per dedicated reliable stream; the ID is only a sanity check.
    let mut request = Message::new(1, MessageType::Query, OpCode::Query);
    request.metadata.recursion_desired = true;
    request.add_query(Query::query(name.clone(), RecordType::A));
    let wire = request
        .to_vec()
        .map_err(|_| invalid("Soar DNS encode failed"))?;
    stream.write_u16(wire.len() as u16).await?;
    stream.write_all(&wire).await?;
    let size = stream.read_u16().await? as usize;
    if !(12..=16_384).contains(&size) {
        return Err(invalid("invalid Soar DNS response length"));
    }
    let mut wire = vec![0; size];
    stream.read_exact(&mut wire).await?;
    let response = Message::from_vec(&wire).map_err(|_| invalid("invalid Soar DNS response"))?;
    if response.metadata.id != request.metadata.id
        || response.metadata.message_type != MessageType::Response
        || response.metadata.op_code != OpCode::Query
        || response.metadata.truncation
        || response.metadata.response_code != ResponseCode::NoError
        || response.queries != request.queries
    {
        return Err(invalid("Soar DNS reply did not match the query"));
    }
    // Only A records owned by the question or its CNAME chain, not unrelated
    // answers or additionals. The number of stages and candidates is bounded.
    let mut owner = name;
    let mut seen = Vec::new();
    for _ in 0..8 {
        if seen.contains(&owner) {
            break;
        }
        let mut candidates = Vec::new();
        let mut alias = None;
        for record in &response.answers {
            if record.name != owner || record.dns_class != DNSClass::IN {
                continue;
            }
            match &record.data {
                RData::A(a) if forwardable(a.0) && !candidates.contains(&a.0) => {
                    candidates.push(a.0);
                    if candidates.len() == 4 {
                        break;
                    }
                }
                RData::CNAME(cname) => {
                    if alias.as_ref().is_some_and(|old| old != &cname.0) {
                        return Err(invalid("conflicting Soar DNS aliases"));
                    }
                    alias = Some(cname.0.clone());
                }
                _ => {}
            }
        }
        if !candidates.is_empty() {
            if alias.is_some() {
                return Err(invalid("ambiguous Soar DNS answer"));
            }
            return Ok(candidates);
        }
        seen.push(owner);
        let Some(next) = alias else {
            break;
        };
        owner = next;
    }
    Err(invalid("Soar DNS returned no usable IPv4 address"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use hickory_proto::rr::{
        Record,
        rdata::{A, CNAME},
    };

    fn policy(allowlist: bool) -> Policy {
        Policy::from_json(&format!(
            r#"{{"allowlist":{allowlist},"domains":["example.org"],"cidrs":["203.0.113.0/24"],"resolver":"9.9.9.9","password":"3aefea96-3a80-4733-b504-e93541042669"}}"#
        )).unwrap()
    }

    #[test]
    fn ipv4_and_domain_rules_form_a_union() {
        let selected = "203.0.113.1:443".parse().unwrap();
        let other = "192.0.2.1:443".parse().unwrap();
        let dns = "9.9.9.9:53".parse().unwrap();
        assert!(policy(true).use_tunnel("sub.example.org.", other));
        assert!(policy(true).use_tunnel("other.org", selected));
        assert!(!policy(true).use_tunnel("badexample.org", other));
        assert!(!policy(false).use_tunnel("sub.example.org", other));
        assert!(!policy(false).use_tunnel("other.org", selected));
        assert!(policy(false).use_tunnel("badexample.org", other));
        assert!(policy(true).use_tunnel("9.9.9.9", dns));
        assert!(policy(false).use_tunnel("9.9.9.9", dns));
    }

    #[test]
    fn policy_never_forwards_to_local_or_synthetic_v4() {
        for addr in [
            "127.0.0.1",
            "192.168.1.1",
            "100.64.0.1",
            "198.18.0.1",
            "224.1.0.1",
        ] {
            assert!(!forwardable(addr.parse().unwrap()), "{addr}");
        }
        assert!(forwardable("9.9.9.9".parse().unwrap()));
    }

    #[tokio::test]
    async fn lookup_pins_only_a_records_from_the_requested_name_chain() {
        let (mut client, mut peer) = tokio::io::duplex(8192);
        let server = async {
            let count = peer.read_u16().await.unwrap() as usize;
            let mut query = vec![0; count];
            peer.read_exact(&mut query).await.unwrap();
            let request = Message::from_vec(&query).unwrap();
            let mut response = Message::new(1, MessageType::Response, OpCode::Query);
            response.queries = request.queries;
            let alias = Name::from_ascii("alias.example.").unwrap();
            let unrelated = Name::from_ascii("other.example.").unwrap();
            response.add_answer(Record::from_rdata(
                response.queries[0].name().clone(),
                30,
                RData::CNAME(CNAME(alias.clone())),
            ));
            response.add_answer(Record::from_rdata(
                unrelated,
                30,
                RData::A(A("192.0.2.1".parse().unwrap())),
            ));
            response.add_answer(Record::from_rdata(
                alias.clone(),
                30,
                RData::A(A("127.0.0.1".parse().unwrap())),
            ));
            response.add_answer(Record::from_rdata(
                alias,
                30,
                RData::A(A("203.0.113.7".parse().unwrap())),
            ));
            let out = response.to_vec().unwrap();
            peer.write_u16(out.len() as u16).await.unwrap();
            peer.write_all(&out).await.unwrap();
        };
        let (r, ()) = tokio::join!(lookup_v4(&mut client, "test.example"), server);
        assert_eq!(r.unwrap(), vec![Ipv4Addr::new(203, 0, 113, 7)]);
    }
}
