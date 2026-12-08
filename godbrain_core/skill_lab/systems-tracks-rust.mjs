// Rust 2021 (-D warnings, zero unsafe) track expansion: Levels 5-12.

export const RUST_ADVANCED_COURSES = [
  {
    id: 'rust-lru-ttl-cache-v1',
    track: 'rust',
    discipline: 'Rust 2021 -D warnings',
    level: 5,
    title: 'Safe zero-unsafe bounded LRU + monotonic TTL cache',
    fileName: 'solution.rs',
    prerequisites: ['rust-framed-codec-v1'],
    brief: [
      'Write a Rust 2021 module `solution.rs` (`-D warnings`, zero `unsafe`) defining `pub struct TtlLruCache<V>`.',
      'Public API:',
      '- `pub fn new(capacity: usize) -> Self`',
      '- `pub fn put(&mut self, key: String, value: V, now_ms: u64, ttl_ms: u64)` — expires at `now_ms.saturating_add(ttl_ms)`. First purge expired entries (`now_ms >= expires_at`); if still at capacity and key is new, evict LRU entry.',
      '- `pub fn get(&mut self, key: &str, now_ms: u64) -> Option<&V>` — returns `None` (and removes entry) if expired (`now_ms >= expires_at`); otherwise marks entry MRU and returns `Some(&V)`.',
      '- `pub fn purge_expired(&mut self, now_ms: u64) -> usize` — removes all expired entries and returns how many were removed.',
      '- `pub fn len(&self) -> usize` and `pub fn is_empty(&self) -> bool`.',
    ].join('\n'),
    reference: `use std::collections::HashMap;

struct Entry<V> {
    value: V,
    expires_at: u64,
    last_used: u64,
}

pub struct TtlLruCache<V> {
    cap: usize,
    tick: u64,
    map: HashMap<String, Entry<V>>,
}

impl<V> TtlLruCache<V> {
    pub fn new(capacity: usize) -> Self {
        Self { cap: capacity, tick: 0, map: HashMap::new() }
    }

    pub fn purge_expired(&mut self, now_ms: u64) -> usize {
        let before = self.map.len();
        self.map.retain(|_, e| now_ms < e.expires_at);
        before - self.map.len()
    }

    pub fn put(&mut self, key: String, value: V, now_ms: u64, ttl_ms: u64) {
        if self.cap == 0 || ttl_ms == 0 {
            self.map.remove(&key);
            return;
        }
        self.purge_expired(now_ms);
        self.tick = self.tick.wrapping_add(1);
        let tick = self.tick;
        let expires_at = now_ms.saturating_add(ttl_ms);
        if !self.map.contains_key(&key) && self.map.len() >= self.cap {
            if let Some(victim) = self
                .map
                .iter()
                .min_by_key(|(_, e)| e.last_used)
                .map(|(k, _)| k.clone())
            {
                self.map.remove(&victim);
            }
        }
        self.map.insert(key, Entry { value, expires_at, last_used: tick });
    }

    pub fn get(&mut self, key: &str, now_ms: u64) -> Option<&V> {
        let expired = self.map.get(key).map(|e| now_ms >= e.expires_at)?;
        if expired {
            self.map.remove(key);
            return None;
        }
        self.tick = self.tick.wrapping_add(1);
        let tick = self.tick;
        if let Some(entry) = self.map.get_mut(key) {
            entry.last_used = tick;
            Some(&entry.value)
        } else {
            None
        }
    }

    pub fn len(&self) -> usize {
        self.map.len()
    }

    pub fn is_empty(&self) -> bool {
        self.map.is_empty()
    }
}
`,
    harness(seed, nonce = String(seed)) {
      const ttl = seed === 1 ? 100 : 250;
      return `mod solution;
use solution::TtlLruCache;
fn main() {
    let mut c = TtlLruCache::new(2);
    c.put("a".into(), 10u32, 1000, ${ttl});
    c.put("b".into(), 20u32, 1000, ${ttl * 2});
    assert_eq!(c.get("a", 1010), Some(&10));
    c.put("c".into(), 30u32, 1020, ${ttl * 2});
    assert_eq!(c.get("b", 1020), None);
    assert_eq!(c.get("a", 1000 + ${ttl}), None);
    assert_eq!(c.len(), 1);
    assert_eq!(c.purge_expired(1020 + ${ttl * 2}), 1);
    assert!(c.is_empty());
    println!("PASS:${nonce}");
}
`;
    },
  },

  {
    id: 'rust-varint-tlv-v1',
    track: 'rust',
    discipline: 'Rust 2021 -D warnings',
    level: 6,
    title: 'Canonical LEB128 varint & TLV wire-protocol codec',
    fileName: 'solution.rs',
    prerequisites: ['rust-lru-ttl-cache-v1'],
    brief: [
      'Write a Rust 2021 module `solution.rs` (`-D warnings`, zero `unsafe`) implementing unsigned LEB128 varint + TLV encoding/decoding.',
      'Public API:',
      '- `pub fn encode_varint(val: u64, out: &mut Vec<u8>)`',
      '- `pub fn decode_varint(buf: &[u8]) -> Result<(u64, usize), String>` — rejects truncated streams, >10-byte overflow (or 10th byte `> 1`), AND non-canonical trailing-zero encodings (like `[0x80, 0x00]`).',
      '- `#[derive(Debug, Clone, PartialEq, Eq)] pub struct TlvRecord { pub tag: u64, pub value: Vec<u8> }`',
      '- `pub fn encode_tlvs(records: &[TlvRecord]) -> Vec<u8>` — each record is `varint(tag) || varint(value.len()) || value`.',
      '- `pub fn decode_tlvs(buf: &[u8]) -> Result<Vec<TlvRecord>, String>` — decodes all records strictly until end of slice; rejects truncation or length overflow.',
    ].join('\n'),
    reference: `#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TlvRecord {
    pub tag: u64,
    pub value: Vec<u8>,
}

pub fn encode_varint(mut val: u64, out: &mut Vec<u8>) {
    loop {
        let mut byte = (val & 0x7F) as u8;
        val >>= 7;
        if val != 0 {
            byte |= 0x80;
        }
        out.push(byte);
        if val == 0 {
            break;
        }
    }
}

pub fn decode_varint(buf: &[u8]) -> Result<(u64, usize), String> {
    let mut val: u64 = 0;
    for (idx, &b) in buf.iter().enumerate() {
        if idx == 9 && b > 1 {
            return Err("varint overflow".to_string());
        }
        if idx >= 10 {
            return Err("varint too long".to_string());
        }
        let low = (b & 0x7F) as u64;
        if (b & 0x80) == 0 {
            if idx > 0 && low == 0 {
                return Err("non-canonical varint".to_string());
            }
            val |= low << (idx * 7);
            return Ok((val, idx + 1));
        }
        val |= low << (idx * 7);
    }
    Err("truncated varint".to_string())
}

pub fn encode_tlvs(records: &[TlvRecord]) -> Vec<u8> {
    let mut out = Vec::new();
    for rec in records {
        encode_varint(rec.tag, &mut out);
        encode_varint(rec.value.len() as u64, &mut out);
        out.extend_from_slice(&rec.value);
    }
    out
}

pub fn decode_tlvs(buf: &[u8]) -> Result<Vec<TlvRecord>, String> {
    let mut out = Vec::new();
    let mut pos = 0usize;
    while pos < buf.len() {
        let (tag, n1) = decode_varint(&buf[pos..])?;
        pos += n1;
        let (len_u64, n2) = decode_varint(&buf[pos..])?;
        pos += n2;
        let len = usize::try_from(len_u64).map_err(|_| "length overflow".to_string())?;
        if buf.len().saturating_sub(pos) < len {
            return Err("truncated tlv payload".to_string());
        }
        out.push(TlvRecord { tag, value: buf[pos..pos + len].to_vec() });
        pos += len;
    }
    Ok(out)
}
`,
    harness(seed, nonce = String(seed)) {
      const big = seed === 1 ? 'u64::MAX' : '0x1234_5678_9ABC_DEF0u64';
      return `mod solution;
use solution::{decode_tlvs, decode_varint, encode_tlvs, encode_varint, TlvRecord};
fn main() {
    let mut vb = Vec::new();
    encode_varint(${big}, &mut vb);
    let (v, used) = decode_varint(&vb).unwrap();
    assert_eq!(v, ${big});
    assert_eq!(used, vb.len());
    assert!(decode_varint(&[0x80, 0x00]).is_err());
    assert!(decode_varint(&[0x80]).is_err());
    assert!(decode_varint(&[0xFF; 10]).is_err());
    let recs = vec![
        TlvRecord { tag: 1, value: b"hello".to_vec() },
        TlvRecord { tag: 300, value: vec![] },
    ];
    let wire = encode_tlvs(&recs);
    assert_eq!(decode_tlvs(&wire).unwrap(), recs);
    assert!(decode_tlvs(&wire[..wire.len() - 1]).is_err());
    println!("PASS:${nonce}");
}
`;
    },
  },

  {
    id: 'rust-cron-matcher-v1',
    track: 'rust',
    discipline: 'Rust 2021 -D warnings',
    level: 7,
    title: 'Pure-Rust 5-field Cron parser & calendar-accurate matcher',
    fileName: 'solution.rs',
    prerequisites: ['rust-varint-tlv-v1'],
    brief: [
      'Write a zero-dependency Rust 2021 module `solution.rs` (`-D warnings`, zero `unsafe`).',
      'Types & API:',
      '- `#[derive(Debug, Clone, Copy, PartialEq, Eq)] pub struct UtcDateTime { pub year: i32, pub month: u8, pub day: u8, pub hour: u8, pub minute: u8 }`',
      '- `pub struct CronExpr` with:',
      '  - `pub fn parse(spec: &str) -> Result<Self, String>` — strict 5 fields (`min 0-59`, `hour 0-23`, `dom 1-31`, `month 1-12`, `dow 0-6` with 0=Sunday), supporting `*`, `*/s`, `n`, `a-b`, `a-b/s`, and comma lists.',
      '  - `pub fn matches(&self, dt: UtcDateTime) -> bool` — computes exact day-of-week (Sakamoto/Zeller Gregorian calendar) and checks all 5 fields.',
      '  - `pub fn next_after(&self, dt: UtcDateTime) -> Result<UtcDateTime, String>` — earliest valid `UtcDateTime` strictly after `dt` (handling month lengths and leap years).',
    ].join('\n'),
    reference: `#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct UtcDateTime {
    pub year: i32,
    pub month: u8,
    pub day: u8,
    pub hour: u8,
    pub minute: u8,
}

pub struct CronExpr {
    mins: u64,
    hours: u32,
    doms: u32,
    months: u16,
    dows: u8,
}

fn is_leap(y: i32) -> bool {
    (y % 4 == 0 && y % 100 != 0) || (y % 400 == 0)
}

fn days_in_month(y: i32, m: u8) -> u8 {
    match m {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 => if is_leap(y) { 29 } else { 28 },
        _ => 0,
    }
}

fn day_of_week(y: i32, m: u8, d: u8) -> u8 {
    const T: [i32; 12] = [0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4];
    let yy = if m < 3 { y - 1 } else { y };
    let w = (yy + yy / 4 - yy / 100 + yy / 400 + T[(m - 1) as usize] + i32::from(d)) % 7;
    ((w + 7) % 7) as u8
}

fn parse_field(spec: &str, min: u8, max: u8) -> Result<u64, String> {
    let mut mask: u64 = 0;
    for part in spec.split(',') {
        if part.is_empty() {
            return Err("empty cron item".to_string());
        }
        let (base, step) = if let Some((b, s)) = part.split_once('/') {
            let st: u8 = s.parse().map_err(|_| "invalid step".to_string())?;
            if st == 0 {
                return Err("zero step".to_string());
            }
            (b, st)
        } else {
            (part, 1u8)
        };
        if base == "*" {
            let mut v = min;
            while v <= max {
                mask |= 1u64 << v;
                match v.checked_add(step) { Some(n) => v = n, None => break }
            }
        } else if let Some((a, b)) = base.split_once('-') {
            let lo: u8 = a.parse().map_err(|_| "invalid range start".to_string())?;
            let hi: u8 = b.parse().map_err(|_| "invalid range end".to_string())?;
            if lo < min || hi > max || lo > hi {
                return Err("range out of bounds".to_string());
            }
            let mut v = lo;
            while v <= hi {
                mask |= 1u64 << v;
                match v.checked_add(step) { Some(n) => v = n, None => break }
            }
        } else {
            let lo: u8 = base.parse().map_err(|_| "invalid value".to_string())?;
            if lo < min || lo > max {
                return Err("value out of bounds".to_string());
            }
            if part.contains('/') {
                let mut v = lo;
                while v <= max {
                    mask |= 1u64 << v;
                    match v.checked_add(step) { Some(n) => v = n, None => break }
                }
            } else {
                mask |= 1u64 << lo;
            }
        }
    }
    Ok(mask)
}

impl CronExpr {
    pub fn parse(spec: &str) -> Result<Self, String> {
        let parts: Vec<&str> = spec.split_whitespace().collect();
        if parts.len() != 5 {
            return Err("expected 5 fields".to_string());
        }
        Ok(Self {
            mins: parse_field(parts[0], 0, 59)?,
            hours: parse_field(parts[1], 0, 23)? as u32,
            doms: parse_field(parts[2], 1, 31)? as u32,
            months: parse_field(parts[3], 1, 12)? as u16,
            dows: parse_field(parts[4], 0, 6)? as u8,
        })
    }

    pub fn matches(&self, dt: UtcDateTime) -> bool {
        if dt.month < 1 || dt.month > 12 || dt.day < 1 || dt.day > days_in_month(dt.year, dt.month) || dt.hour > 23 || dt.minute > 59 {
            return false;
        }
        let dow = day_of_week(dt.year, dt.month, dt.day);
        ((self.mins >> dt.minute) & 1) != 0
            && ((self.hours >> dt.hour) & 1) != 0
            && ((self.doms >> dt.day) & 1) != 0
            && ((self.months >> dt.month) & 1) != 0
            && ((self.dows >> dow) & 1) != 0
    }

    pub fn next_after(&self, mut dt: UtcDateTime) -> Result<UtcDateTime, String> {
        let limit_year = dt.year + 8;
        // advance by 1 minute
        dt.minute += 1;
        if dt.minute >= 60 {
            dt.minute = 0;
            dt.hour += 1;
            if dt.hour >= 24 {
                dt.hour = 0;
                Self::inc_day(&mut dt);
            }
        }
        while dt.year <= limit_year {
            if ((self.months >> dt.month) & 1) == 0 {
                dt.month += 1;
                if dt.month > 12 { dt.month = 1; dt.year += 1; }
                dt.day = 1; dt.hour = 0; dt.minute = 0;
                continue;
            }
            let dow = day_of_week(dt.year, dt.month, dt.day);
            if ((self.doms >> dt.day) & 1) == 0 || ((self.dows >> dow) & 1) == 0 {
                Self::inc_day(&mut dt);
                dt.hour = 0; dt.minute = 0;
                continue;
            }
            if ((self.hours >> dt.hour) & 1) == 0 {
                dt.hour += 1;
                dt.minute = 0;
                if dt.hour >= 24 { dt.hour = 0; Self::inc_day(&mut dt); }
                continue;
            }
            if ((self.mins >> dt.minute) & 1) == 0 {
                dt.minute += 1;
                if dt.minute >= 60 {
                    dt.minute = 0;
                    dt.hour += 1;
                    if dt.hour >= 24 { dt.hour = 0; Self::inc_day(&mut dt); }
                }
                continue;
            }
            return Ok(dt);
        }
        Err("no matching run within 8 years".to_string())
    }

    fn inc_day(dt: &mut UtcDateTime) {
        dt.day += 1;
        if dt.day > days_in_month(dt.year, dt.month) {
            dt.day = 1;
            dt.month += 1;
            if dt.month > 12 {
                dt.month = 1;
                dt.year += 1;
            }
        }
    }
}
`,
    harness(seed, nonce = String(seed)) {
      const startYear = seed === 1 ? 2026 : 2027;
      return `mod solution;
use solution::{CronExpr, UtcDateTime};
fn main() {
    let c = CronExpr::parse("*/15 9-17 * * 1-5").unwrap();
    let n = c.next_after(UtcDateTime { year: 2026, month: 12, day: 4, hour: 17, minute: 50 }).unwrap();
    assert_eq!(n, UtcDateTime { year: 2026, month: 12, day: 7, hour: 9, minute: 0 });
    assert!(c.matches(n));
    let leap = CronExpr::parse("0 0 29 2 *").unwrap();
    let nl = leap.next_after(UtcDateTime { year: ${startYear}, month: 2, day: 28, hour: 23, minute: 59 }).unwrap();
    assert_eq!(nl, UtcDateTime { year: 2028, month: 2, day: 29, hour: 0, minute: 0 });
    assert!(CronExpr::parse("60 * * * *").is_err());
    assert!(CronExpr::parse("*/0 * * * *").is_err());
    println!("PASS:${nonce}");
}
`;
    },
  },

  {
    id: 'rust-http-chunked-v1',
    track: 'rust',
    discipline: 'Rust 2021 -D warnings',
    level: 8,
    title: 'Incremental HTTP/1.1 Transfer-Encoding: chunked state-machine decoder',
    fileName: 'solution.rs',
    prerequisites: ['rust-cron-matcher-v1'],
    brief: [
      'Write a Rust 2021 module `solution.rs` (`-D warnings`, zero `unsafe`) implementing an incremental `ChunkedDecoder` state machine.',
      'Public API:',
      '- `#[derive(Debug, PartialEq, Eq)] pub enum DecodeStatus { Incomplete, Done }`',
      '- `pub struct ChunkedDecoder` with:',
      '  - `pub fn new(max_body_bytes: usize) -> Self`',
      '  - `pub fn feed(&mut self, bytes: &[u8]) -> Result<DecodeStatus, String>` — must work identically whether fed all bytes at once OR 1 byte at a time!',
      '  - `pub fn body(&self) -> &[u8]`',
      '  - `pub fn trailers(&self) -> &[(String, String)]`',
      'Rules:',
      '- Support hex chunk sizes (upper/lower), optional `;ext=val` chunk extensions, `\\r\\n` framing, `0\\r\\n` terminal chunk, optional trailer header lines (`Name: Value\\r\\n`) terminated by empty `\\r\\n`.',
      '- Reject invalid hex, size/body exceeding `max_body_bytes`, malformed CRLF, or extra bytes after `Done`.',
    ].join('\n'),
    reference: `#[derive(Debug, PartialEq, Eq)]
pub enum DecodeStatus {
    Incomplete,
    Done,
}

enum State {
    SizeLine,
    ChunkData(usize),
    ChunkCr,
    ChunkLf,
    Trailers,
    Done,
}

pub struct ChunkedDecoder {
    max_body: usize,
    state: State,
    line: Vec<u8>,
    body: Vec<u8>,
    trailers: Vec<(String, String)>,
}

impl ChunkedDecoder {
    pub fn new(max_body_bytes: usize) -> Self {
        Self {
            max_body: max_body_bytes,
            state: State::SizeLine,
            line: Vec::new(),
            body: Vec::new(),
            trailers: Vec::new(),
        }
    }

    pub fn body(&self) -> &[u8] {
        &self.body
    }

    pub fn trailers(&self) -> &[(String, String)] {
        &self.trailers
    }

    pub fn feed(&mut self, bytes: &[u8]) -> Result<DecodeStatus, String> {
        let mut i = 0usize;
        while i < bytes.len() {
            match self.state {
                State::Done => return Err("unexpected trailing bytes after terminal chunk".to_string()),
                State::SizeLine => {
                    let b = bytes[i];
                    i += 1;
                    self.line.push(b);
                    if self.line.len() > 1024 {
                        return Err("chunk size line too long".to_string());
                    }
                    if self.line.ends_with(b"\\r\\n") {
                        let raw = std::str::from_utf8(&self.line[..self.line.len() - 2])
                            .map_err(|_| "invalid utf8 in chunk size".to_string())?;
                        let size_part = raw.split(';').next().unwrap_or("").trim();
                        if size_part.is_empty() || !size_part.bytes().all(|c| c.is_ascii_hexdigit()) {
                            return Err("invalid hex chunk size".to_string());
                        }
                        let sz = usize::from_str_radix(size_part, 16)
                            .map_err(|_| "chunk size overflow".to_string())?;
                        if self.body.len().saturating_add(sz) > self.max_body {
                            return Err("body exceeds max_body_bytes".to_string());
                        }
                        self.line.clear();
                        if sz == 0 {
                            self.state = State::Trailers;
                        } else {
                            self.state = State::ChunkData(sz);
                        }
                    }
                }
                State::ChunkData(rem) => {
                    let take = rem.min(bytes.len() - i);
                    self.body.extend_from_slice(&bytes[i..i + take]);
                    i += take;
                    let left = rem - take;
                    if left == 0 {
                        self.state = State::ChunkCr;
                    } else {
                        self.state = State::ChunkData(left);
                    }
                }
                State::ChunkCr => {
                    if bytes[i] != b'\\r' {
                        return Err("expected CR after chunk data".to_string());
                    }
                    i += 1;
                    self.state = State::ChunkLf;
                }
                State::ChunkLf => {
                    if bytes[i] != b'\\n' {
                        return Err("expected LF after chunk data".to_string());
                    }
                    i += 1;
                    self.state = State::SizeLine;
                }
                State::Trailers => {
                    let b = bytes[i];
                    i += 1;
                    self.line.push(b);
                    if self.line.len() > 4096 {
                        return Err("trailer line too long".to_string());
                    }
                    if self.line.ends_with(b"\\r\\n") {
                        let raw = std::str::from_utf8(&self.line[..self.line.len() - 2])
                            .map_err(|_| "invalid utf8 trailer".to_string())?;
                        if raw.is_empty() {
                            self.line.clear();
                            self.state = State::Done;
                        } else {
                            let (k, v) = raw.split_once(':').ok_or_else(|| "malformed trailer".to_string())?;
                            self.trailers.push((k.trim().to_string(), v.trim().to_string()));
                            self.line.clear();
                        }
                    }
                }
            }
        }
        Ok(match self.state {
            State::Done => DecodeStatus::Done,
            _ => DecodeStatus::Incomplete,
        })
    }
}
`,
    harness(seed, nonce = String(seed)) {
      const msg = seed === 1 ? 'HelloWorld!' : 'SystemsGym!';
      return `mod solution;
use solution::{ChunkedDecoder, DecodeStatus};
fn main() {
    let wire = b"5;ext=1\\r\\n${msg.slice(0, 5)}\\r\\n6\\r\\n${msg.slice(5)}\\r\\n0\\r\\nX-Check: ok\\r\\n\\r\\n";
    let mut d = ChunkedDecoder::new(64);
    let mut last = DecodeStatus::Incomplete;
    for chunk in wire.chunks(1) {
        last = d.feed(chunk).unwrap();
    }
    assert_eq!(last, DecodeStatus::Done);
    assert_eq!(d.body(), b"${msg}");
    assert_eq!(d.trailers(), &[("X-Check".to_string(), "ok".to_string())]);
    assert!(d.feed(b"x").is_err());
    let mut small = ChunkedDecoder::new(4);
    assert!(small.feed(wire).is_err());
    println!("PASS:${nonce}");
}
`;
    },
  },

  {
    id: 'rust-bencode-codec-v1',
    track: 'rust',
    discipline: 'Rust 2021 -D warnings',
    level: 9,
    title: 'Strict canonical Bencode parser & serializer (sorted keys, depth cap)',
    fileName: 'solution.rs',
    prerequisites: ['rust-http-chunked-v1'],
    brief: [
      'Write a Rust 2021 module `solution.rs` (`-D warnings`, zero `unsafe`) implementing strict BitTorrent Bencode.',
      'Types & API:',
      '- `#[derive(Debug, Clone, PartialEq, Eq)] pub enum BVal { Int(i64), Bytes(Vec<u8>), List(Vec<BVal>), Dict(BTreeMap<Vec<u8>, BVal>) }`',
      '- `pub fn bencode_decode(input: &[u8], max_depth: usize) -> Result<BVal, String>`',
      '- `pub fn bencode_encode(val: &BVal) -> Vec<u8>`',
      'Strict rules:',
      '- Integers `i<n>e`: reject `-0`, leading zeros (`i03e`, `i-03e`), empty `ie`, and `i64` overflow.',
      '- Byte strings `<len>:<bytes>`: reject leading zeros in length (`03:abc`), negative lengths, and truncation.',
      '- Dicts `d...e`: keys must be byte strings in STRICTLY ASCENDING lexicographic order (reject duplicates or unsorted keys).',
      '- Enforce `max_depth` on nested lists/dicts and reject trailing bytes after top-level value.',
    ].join('\n'),
    reference: `use std::collections::BTreeMap;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BVal {
    Int(i64),
    Bytes(Vec<u8>),
    List(Vec<BVal>),
    Dict(BTreeMap<Vec<u8>, BVal>),
}

pub fn bencode_encode(val: &BVal) -> Vec<u8> {
    let mut out = Vec::new();
    encode_into(val, &mut out);
    out
}

fn encode_into(val: &BVal, out: &mut Vec<u8>) {
    match val {
        BVal::Int(n) => {
            out.push(b'i');
            out.extend_from_slice(n.to_string().as_bytes());
            out.push(b'e');
        }
        BVal::Bytes(b) => {
            out.extend_from_slice(b.len().to_string().as_bytes());
            out.push(b':');
            out.extend_from_slice(b);
        }
        BVal::List(items) => {
            out.push(b'l');
            for it in items {
                encode_into(it, out);
            }
            out.push(b'e');
        }
        BVal::Dict(map) => {
            out.push(b'd');
            for (k, v) in map {
                out.extend_from_slice(k.len().to_string().as_bytes());
                out.push(b':');
                out.extend_from_slice(k);
                encode_into(v, out);
            }
            out.push(b'e');
        }
    }
}

pub fn bencode_decode(input: &[u8], max_depth: usize) -> Result<BVal, String> {
    let mut pos = 0usize;
    let val = parse_val(input, &mut pos, 0, max_depth)?;
    if pos != input.len() {
        return Err("trailing bytes".to_string());
    }
    Ok(val)
}

fn parse_bytes(input: &[u8], pos: &mut usize) -> Result<Vec<u8>, String> {
    let start = *pos;
    while *pos < input.len() && input[*pos].is_ascii_digit() {
        *pos += 1;
    }
    if *pos == start || *pos >= input.len() || input[*pos] != b':' {
        return Err("invalid byte string length".to_string());
    }
    let len_bytes = &input[start..*pos];
    if len_bytes.len() > 1 && len_bytes[0] == b'0' {
        return Err("leading zero in length".to_string());
    }
    let len_str = std::str::from_utf8(len_bytes).map_err(|_| "bad utf8".to_string())?;
    let len: usize = len_str.parse().map_err(|_| "length overflow".to_string())?;
    *pos += 1;
    if input.len().saturating_sub(*pos) < len {
        return Err("truncated byte string".to_string());
    }
    let data = input[*pos..*pos + len].to_vec();
    *pos += len;
    Ok(data)
}

fn parse_val(input: &[u8], pos: &mut usize, depth: usize, max_depth: usize) -> Result<BVal, String> {
    if *pos >= input.len() {
        return Err("unexpected eof".to_string());
    }
    match input[*pos] {
        b'i' => {
            *pos += 1;
            let start = *pos;
            while *pos < input.len() && input[*pos] != b'e' {
                *pos += 1;
            }
            if *pos >= input.len() {
                return Err("unterminated integer".to_string());
            }
            let s = std::str::from_utf8(&input[start..*pos]).map_err(|_| "bad utf8 int".to_string())?;
            *pos += 1;
            if s.is_empty() || s == "-0" {
                return Err("invalid integer".to_string());
            }
            let digits = s.strip_prefix('-').unwrap_or(s);
            if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
                return Err("non-digit integer".to_string());
            }
            if digits.len() > 1 && digits.starts_with('0') {
                return Err("leading zero integer".to_string());
            }
            let v: i64 = s.parse().map_err(|_| "i64 overflow".to_string())?;
            Ok(BVal::Int(v))
        }
        b'l' => {
            if depth + 1 > max_depth {
                return Err("max depth exceeded".to_string());
            }
            *pos += 1;
            let mut items = Vec::new();
            while *pos < input.len() && input[*pos] != b'e' {
                items.push(parse_val(input, pos, depth + 1, max_depth)?);
            }
            if *pos >= input.len() {
                return Err("unterminated list".to_string());
            }
            *pos += 1;
            Ok(BVal::List(items))
        }
        b'd' => {
            if depth + 1 > max_depth {
                return Err("max depth exceeded".to_string());
            }
            *pos += 1;
            let mut map = BTreeMap::new();
            let mut prev_key: Option<Vec<u8>> = None;
            while *pos < input.len() && input[*pos] != b'e' {
                let k = parse_bytes(input, pos)?;
                if let Some(ref pk) = prev_key {
                    if k <= *pk {
                        return Err("dict keys not strictly sorted".to_string());
                    }
                }
                let v = parse_val(input, pos, depth + 1, max_depth)?;
                prev_key = Some(k.clone());
                map.insert(k, v);
            }
            if *pos >= input.len() {
                return Err("unterminated dict".to_string());
            }
            *pos += 1;
            Ok(BVal::Dict(map))
        }
        b'0'..=b'9' => Ok(BVal::Bytes(parse_bytes(input, pos)?)),
        _ => Err("unexpected bencode prefix".to_string()),
    }
}
`,
    harness(seed, nonce = String(seed)) {
      const val = seed === 1 ? -42 : 1337;
      return `mod solution;
use std::collections::BTreeMap;
use solution::{bencode_decode, bencode_encode, BVal};
fn main() {
    let mut m = BTreeMap::new();
    m.insert(b"alpha".to_vec(), BVal::Int(${val}));
    m.insert(b"beta".to_vec(), BVal::List(vec![BVal::Bytes(b"hi".to_vec())]));
    let root = BVal::Dict(m);
    let wire = bencode_encode(&root);
    assert_eq!(bencode_decode(&wire, 8).unwrap(), root);
    assert!(bencode_decode(b"i-0e", 8).is_err());
    assert!(bencode_decode(b"i01e", 8).is_err());
    assert!(bencode_decode(b"d1:bi1e1:ai2ee", 8).is_err());
    assert!(bencode_decode(b"llleee", 2).is_err());
    println!("PASS:${nonce}");
}
`;
    },
  },

  {
    id: 'rust-graph-dijkstra-v1',
    track: 'rust',
    discipline: 'Rust 2021 -D warnings',
    level: 10,
    title: 'Weighted directed graph Dijkstra shortest-path with overflow guards',
    fileName: 'solution.rs',
    prerequisites: ['rust-bencode-codec-v1'],
    brief: [
      'Write a Rust 2021 module `solution.rs` (`-D warnings`, zero `unsafe`) implementing deterministic Dijkstra shortest paths.',
      'Types & API:',
      '- `#[derive(Debug, Clone, PartialEq, Eq)] pub struct PathResult { pub cost: u64, pub nodes: Vec<usize> }`',
      '- `pub struct WeightedGraph` with:',
      '  - `pub fn new(node_count: usize) -> Self`',
      '  - `pub fn add_edge(&mut self, from: usize, to: usize, weight: u64) -> Result<(), String>` — reject out-of-bounds node indices.',
      '  - `pub fn shortest_path(&self, start: usize, goal: usize) -> Result<Option<PathResult>, String>` — reject out-of-bounds `start`/`goal`, handle `u64` cost overflow safely (`checked_add`), break equal-cost ties deterministically by lexicographically smaller node ID, return `Ok(None)` when unreachable.',
    ].join('\n'),
    reference: `use std::cmp::Reverse;
use std::collections::BinaryHeap;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PathResult {
    pub cost: u64,
    pub nodes: Vec<usize>,
}

pub struct WeightedGraph {
    adj: Vec<Vec<(usize, u64)>>,
}

impl WeightedGraph {
    pub fn new(node_count: usize) -> Self {
        Self { adj: vec![Vec::new(); node_count] }
    }

    pub fn add_edge(&mut self, from: usize, to: usize, weight: u64) -> Result<(), String> {
        if from >= self.adj.len() || to >= self.adj.len() {
            return Err("node index out of bounds".to_string());
        }
        self.adj[from].push((to, weight));
        Ok(())
    }

    pub fn shortest_path(&self, start: usize, goal: usize) -> Result<Option<PathResult>, String> {
        let n = self.adj.len();
        if start >= n || goal >= n {
            return Err("start or goal out of bounds".to_string());
        }
        let mut dist: Vec<Option<u64>> = vec![None; n];
        let mut prev: Vec<Option<usize>> = vec![None; n];
        let mut heap: BinaryHeap<Reverse<(u64, usize)>> = BinaryHeap::new();
        dist[start] = Some(0);
        heap.push(Reverse((0, start)));

        while let Some(Reverse((cost, u))) = heap.pop() {
            if Some(cost) != dist[u] {
                continue;
            }
            if u == goal {
                let mut nodes = Vec::new();
                let mut cur = Some(goal);
                while let Some(x) = cur {
                    nodes.push(x);
                    cur = prev[x];
                }
                nodes.reverse();
                return Ok(Some(PathResult { cost, nodes }));
            }
            for &(v, w) in &self.adj[u] {
                let Some(next_cost) = cost.checked_add(w) else { continue };
                let better = match dist[v] {
                    None => true,
                    Some(cur_best) => next_cost < cur_best || (next_cost == cur_best && prev[v].map_or(true, |p| u < p)),
                };
                if better {
                    dist[v] = Some(next_cost);
                    prev[v] = Some(u);
                    heap.push(Reverse((next_cost, v)));
                }
            }
        }
        Ok(None)
    }
}
`,
    harness(seed, nonce = String(seed)) {
      const w = seed === 1 ? 5 : 9;
      return `mod solution;
use solution::{PathResult, WeightedGraph};
fn main() {
    let mut g = WeightedGraph::new(5);
    g.add_edge(0, 1, 2).unwrap();
    g.add_edge(1, 3, ${w}).unwrap();
    g.add_edge(0, 2, 1).unwrap();
    g.add_edge(2, 3, ${w + 2}).unwrap();
    g.add_edge(3, 0, 1).unwrap();
    assert!(g.add_edge(0, 9, 1).is_err());
    let p = g.shortest_path(0, 3).unwrap().unwrap();
    assert_eq!(p, PathResult { cost: ${w + 2}, nodes: vec![0, 1, 3] });
    assert_eq!(g.shortest_path(0, 4).unwrap(), None);
    println!("PASS:${nonce}");
}
`;
    },
  },

  {
    id: 'rust-protocol-fsm-v1',
    track: 'rust',
    discipline: 'Rust 2021 -D warnings',
    level: 11,
    title: 'Deterministic TCP-like session lifecycle FSM with replay log',
    fileName: 'solution.rs',
    prerequisites: ['rust-graph-dijkstra-v1'],
    brief: [
      'Write a Rust 2021 module `solution.rs` (`-D warnings`, zero `unsafe`) modeling a strict session protocol state machine.',
      'Types & API:',
      '- `#[derive(Debug, Clone, Copy, PartialEq, Eq)] pub enum ConnState { Closed, SynSent, Established, FinWait, TimeWait }`',
      '- `#[derive(Debug, Clone, Copy, PartialEq, Eq)] pub enum ConnEvent { Open, SynAck, Reset, Close, FinAck, Timeout }`',
      '- `#[derive(Debug, Clone, Copy, PartialEq, Eq)] pub struct Transition { pub from: ConnState, pub event: ConnEvent, pub to: ConnState }`',
      '- `pub struct SessionFsm` with:',
      '  - `pub fn new() -> Self` (starts in `Closed`)',
      '  - `pub fn state(&self) -> ConnState`',
      '  - `pub fn history(&self) -> &[Transition]`',
      '  - `pub fn apply(&mut self, event: ConnEvent) -> Result<ConnState, String>`',
      'Valid transitions (all others return `Err` without mutating state or history):',
      '- `Closed + Open -> SynSent`',
      '- `SynSent + SynAck -> Established`',
      '- `SynSent | Established | FinWait + Reset -> Closed`',
      '- `Established + Close -> FinWait`',
      '- `FinWait + FinAck -> TimeWait`',
      '- `TimeWait + Timeout -> Closed`',
    ].join('\n'),
    reference: `#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConnState {
    Closed,
    SynSent,
    Established,
    FinWait,
    TimeWait,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConnEvent {
    Open,
    SynAck,
    Reset,
    Close,
    FinAck,
    Timeout,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Transition {
    pub from: ConnState,
    pub event: ConnEvent,
    pub to: ConnState,
}

pub struct SessionFsm {
    state: ConnState,
    history: Vec<Transition>,
}

impl Default for SessionFsm {
    fn default() -> Self {
        Self::new()
    }
}

impl SessionFsm {
    pub fn new() -> Self {
        Self { state: ConnState::Closed, history: Vec::new() }
    }

    pub fn state(&self) -> ConnState {
        self.state
    }

    pub fn history(&self) -> &[Transition] {
        &self.history
    }

    pub fn apply(&mut self, event: ConnEvent) -> Result<ConnState, String> {
        let next = match (self.state, event) {
            (ConnState::Closed, ConnEvent::Open) => ConnState::SynSent,
            (ConnState::SynSent, ConnEvent::SynAck) => ConnState::Established,
            (ConnState::SynSent | ConnState::Established | ConnState::FinWait, ConnEvent::Reset) => ConnState::Closed,
            (ConnState::Established, ConnEvent::Close) => ConnState::FinWait,
            (ConnState::FinWait, ConnEvent::FinAck) => ConnState::TimeWait,
            (ConnState::TimeWait, ConnEvent::Timeout) => ConnState::Closed,
            _ => return Err(format!("illegal transition {:?} + {:?}", self.state, event)),
        };
        let from = self.state;
        self.state = next;
        self.history.push(Transition { from, event, to: next });
        Ok(next)
    }
}
`,
    harness(seed, nonce = String(seed)) {
      const doReset = seed === 2;
      return `mod solution;
use solution::{ConnEvent, ConnState, SessionFsm};
fn main() {
    let mut f = SessionFsm::new();
    assert_eq!(f.state(), ConnState::Closed);
    assert!(f.apply(ConnEvent::Close).is_err());
    assert_eq!(f.apply(ConnEvent::Open).unwrap(), ConnState::SynSent);
    assert_eq!(f.apply(ConnEvent::SynAck).unwrap(), ConnState::Established);
    if ${doReset} {
        assert_eq!(f.apply(ConnEvent::Reset).unwrap(), ConnState::Closed);
        assert_eq!(f.history().len(), 3);
    } else {
        assert_eq!(f.apply(ConnEvent::Close).unwrap(), ConnState::FinWait);
        assert_eq!(f.apply(ConnEvent::FinAck).unwrap(), ConnState::TimeWait);
        assert!(f.apply(ConnEvent::Reset).is_err());
        assert_eq!(f.apply(ConnEvent::Timeout).unwrap(), ConnState::Closed);
        assert_eq!(f.history().len(), 5);
    }
    println!("PASS:${nonce}");
}
`;
    },
  },

  {
    id: 'rust-sql-where-v1',
    track: 'rust',
    discipline: 'Rust 2021 -D warnings',
    level: 12,
    title: 'Typed mini-SQL WHERE predicate parser & 3-valued logic evaluator',
    fileName: 'solution.rs',
    prerequisites: ['rust-protocol-fsm-v1'],
    brief: [
      'Write a Rust 2021 module `solution.rs` (`-D warnings`, zero `unsafe`) parsing and evaluating SQL `WHERE` predicates over typed rows.',
      'Types & API:',
      '- `#[derive(Debug, Clone, PartialEq, Eq)] pub enum Cell { Null, Int(i64), Str(String), Bool(bool) }`',
      '- `pub type Row = std::collections::HashMap<String, Cell>;`',
      '- `pub struct Predicate` with:',
      '  - `pub fn parse(sql: &str) -> Result<Self, String>`',
      '  - `pub fn eval(&self, row: &Row) -> bool` (returns true iff 3-valued result is `Some(true)`).',
      'Supported grammar (precedence: `OR` < `AND` < `NOT` < comparisons & parens):',
      '- Case-insensitive keywords: `AND`, `OR`, `NOT`, `IS NULL`, `IS NOT NULL`, `TRUE`, `FALSE`, `IN (...)`.',
      '- Comparisons: `col = lit`, `!=`, `<`, `<=`, `>`, `>=` (comparing with `Null` or missing column yields SQL Unknown `None`).',
      '- 3-valued logic: `Some(true) OR None => Some(true)`, `Some(false) AND None => Some(false)`, `NOT None => None`.',
      '- String literals use single quotes `\'...\'` (with `\'\'` escape).',
    ].join('\n'),
    reference: `use std::collections::HashMap;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Cell {
    Null,
    Int(i64),
    Str(String),
    Bool(bool),
}

pub type Row = HashMap<String, Cell>;

#[derive(Debug, Clone)]
enum Tok {
    Ident(String),
    Int(i64),
    Str(String),
    LParen,
    RParen,
    Comma,
    Eq,
    Ne,
    Lt,
    Le,
    Gt,
    Ge,
}

#[derive(Debug, Clone, Copy)]
enum CmpOp { Eq, Ne, Lt, Le, Gt, Ge }

#[derive(Debug, Clone)]
enum Expr {
    Or(Box<Expr>, Box<Expr>),
    And(Box<Expr>, Box<Expr>),
    Not(Box<Expr>),
    IsNull(String, bool),
    Cmp(String, CmpOp, Cell),
    InList(String, Vec<Cell>),
}

pub struct Predicate {
    root: Expr,
}

fn lex(sql: &str) -> Result<Vec<Tok>, String> {
    let bytes = sql.as_bytes();
    let mut i = 0usize;
    let mut out = Vec::new();
    while i < bytes.len() {
        let b = bytes[i];
        if b.is_ascii_whitespace() { i += 1; continue; }
        match b {
            b'(' => { out.push(Tok::LParen); i += 1; }
            b')' => { out.push(Tok::RParen); i += 1; }
            b',' => { out.push(Tok::Comma); i += 1; }
            b'=' => { out.push(Tok::Eq); i += 1; }
            b'!' if i + 1 < bytes.len() && bytes[i + 1] == b'=' => { out.push(Tok::Ne); i += 2; }
            b'<' if i + 1 < bytes.len() && bytes[i + 1] == b'=' => { out.push(Tok::Le); i += 2; }
            b'<' => { out.push(Tok::Lt); i += 1; }
            b'>' if i + 1 < bytes.len() && bytes[i + 1] == b'=' => { out.push(Tok::Ge); i += 2; }
            b'>' => { out.push(Tok::Gt); i += 1; }
            b'\\'' => {
                i += 1;
                let mut s = String::new();
                let mut closed = false;
                while i < bytes.len() {
                    if bytes[i] == b'\\'' {
                        if i + 1 < bytes.len() && bytes[i + 1] == b'\\'' {
                            s.push('\\'');
                            i += 2;
                        } else {
                            i += 1;
                            closed = true;
                            break;
                        }
                    } else {
                        let ch = sql[i..].chars().next().ok_or_else(|| "bad utf8".to_string())?;
                        s.push(ch);
                        i += ch.len_utf8();
                    }
                }
                if !closed { return Err("unclosed string literal".to_string()); }
                out.push(Tok::Str(s));
            }
            b'-' | b'0'..=b'9' => {
                let start = i;
                if bytes[i] == b'-' { i += 1; }
                let dstart = i;
                while i < bytes.len() && bytes[i].is_ascii_digit() { i += 1; }
                if i == dstart { return Err("invalid number".to_string()); }
                let v: i64 = sql[start..i].parse().map_err(|_| "int overflow".to_string())?;
                out.push(Tok::Int(v));
            }
            c if c.is_ascii_alphabetic() || c == b'_' => {
                let start = i;
                while i < bytes.len() && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_') { i += 1; }
                out.push(Tok::Ident(sql[start..i].to_string()));
            }
            _ => return Err(format!("unexpected byte: {}", b as char)),
        }
    }
    Ok(out)
}

struct Parser {
    toks: Vec<Tok>,
    pos: usize,
}

impl Parser {
    fn peek(&self) -> Option<&Tok> { self.toks.get(self.pos) }
    fn is_kw(&self, kw: &str) -> bool {
        matches!(self.peek(), Some(Tok::Ident(s)) if s.eq_ignore_ascii_case(kw))
    }
    fn next_tok(&mut self) -> Option<Tok> {
        let t = self.toks.get(self.pos).cloned();
        if t.is_some() { self.pos += 1; }
        t
    }

    fn parse_or(&mut self) -> Result<Expr, String> {
        let mut left = self.parse_and()?;
        while self.is_kw("OR") {
            self.pos += 1;
            let right = self.parse_and()?;
            left = Expr::Or(Box::new(left), Box::new(right));
        }
        Ok(left)
    }

    fn parse_and(&mut self) -> Result<Expr, String> {
        let mut left = self.parse_not()?;
        while self.is_kw("AND") {
            self.pos += 1;
            let right = self.parse_not()?;
            left = Expr::And(Box::new(left), Box::new(right));
        }
        Ok(left)
    }

    fn parse_not(&mut self) -> Result<Expr, String> {
        if self.is_kw("NOT") {
            self.pos += 1;
            return Ok(Expr::Not(Box::new(self.parse_not()?)));
        }
        self.parse_atom()
    }

    fn parse_lit(&mut self) -> Result<Cell, String> {
        match self.next_tok() {
            Some(Tok::Int(n)) => Ok(Cell::Int(n)),
            Some(Tok::Str(s)) => Ok(Cell::Str(s)),
            Some(Tok::Ident(ref s)) if s.eq_ignore_ascii_case("TRUE") => Ok(Cell::Bool(true)),
            Some(Tok::Ident(ref s)) if s.eq_ignore_ascii_case("FALSE") => Ok(Cell::Bool(false)),
            Some(Tok::Ident(ref s)) if s.eq_ignore_ascii_case("NULL") => Ok(Cell::Null),
            _ => Err("expected literal".to_string()),
        }
    }

    fn parse_atom(&mut self) -> Result<Expr, String> {
        if matches!(self.peek(), Some(Tok::LParen)) {
            self.pos += 1;
            let e = self.parse_or()?;
            if !matches!(self.next_tok(), Some(Tok::RParen)) {
                return Err("missing )".to_string());
            }
            return Ok(e);
        }
        let col = match self.next_tok() {
            Some(Tok::Ident(s)) => s,
            _ => return Err("expected column name".to_string()),
        };
        if self.is_kw("IS") {
            self.pos += 1;
            let negated = if self.is_kw("NOT") { self.pos += 1; true } else { false };
            if !self.is_kw("NULL") { return Err("expected NULL after IS".to_string()); }
            self.pos += 1;
            return Ok(Expr::IsNull(col, negated));
        }
        if self.is_kw("IN") {
            self.pos += 1;
            if !matches!(self.next_tok(), Some(Tok::LParen)) { return Err("expected ( after IN".to_string()); }
            let mut items = Vec::new();
            loop {
                items.push(self.parse_lit()?);
                match self.peek() {
                    Some(Tok::Comma) => { self.pos += 1; }
                    Some(Tok::RParen) => { self.pos += 1; break; }
                    _ => return Err("expected , or ) in IN list".to_string()),
                }
            }
            return Ok(Expr::InList(col, items));
        }
        let op = match self.next_tok() {
            Some(Tok::Eq) => CmpOp::Eq,
            Some(Tok::Ne) => CmpOp::Ne,
            Some(Tok::Lt) => CmpOp::Lt,
            Some(Tok::Le) => CmpOp::Le,
            Some(Tok::Gt) => CmpOp::Gt,
            Some(Tok::Ge) => CmpOp::Ge,
            _ => return Err("expected comparison operator".to_string()),
        };
        let lit = self.parse_lit()?;
        Ok(Expr::Cmp(col, op, lit))
    }
}

fn eval_cmp(a: &Cell, op: CmpOp, b: &Cell) -> Option<bool> {
    if matches!(a, Cell::Null) || matches!(b, Cell::Null) {
        return None;
    }
    match (a, b) {
        (Cell::Int(x), Cell::Int(y)) => Some(match op {
            CmpOp::Eq => x == y, CmpOp::Ne => x != y,
            CmpOp::Lt => x < y, CmpOp::Le => x <= y,
            CmpOp::Gt => x > y, CmpOp::Ge => x >= y,
        }),
        (Cell::Str(x), Cell::Str(y)) => Some(match op {
            CmpOp::Eq => x == y, CmpOp::Ne => x != y,
            CmpOp::Lt => x < y, CmpOp::Le => x <= y,
            CmpOp::Gt => x > y, CmpOp::Ge => x >= y,
        }),
        (Cell::Bool(x), Cell::Bool(y)) => match op {
            CmpOp::Eq => Some(x == y),
            CmpOp::Ne => Some(x != y),
            _ => None,
        },
        _ => None,
    }
}

fn eval_expr(expr: &Expr, row: &Row) -> Option<bool> {
    match expr {
        Expr::Or(l, r) => match (eval_expr(l, row), eval_expr(r, row)) {
            (Some(true), _) | (_, Some(true)) => Some(true),
            (Some(false), Some(false)) => Some(false),
            _ => None,
        },
        Expr::And(l, r) => match (eval_expr(l, row), eval_expr(r, row)) {
            (Some(false), _) | (_, Some(false)) => Some(false),
            (Some(true), Some(true)) => Some(true),
            _ => None,
        },
        Expr::Not(e) => eval_expr(e, row).map(|v| !v),
        Expr::IsNull(col, negated) => {
            let is_null = matches!(row.get(col), None | Some(Cell::Null));
            Some(if *negated { !is_null } else { is_null })
        }
        Expr::Cmp(col, op, lit) => {
            let val = row.get(col)?;
            eval_cmp(val, *op, lit)
        }
        Expr::InList(col, items) => {
            let val = row.get(col)?;
            if matches!(val, Cell::Null) { return None; }
            let mut saw_unknown = false;
            for item in items {
                match eval_cmp(val, CmpOp::Eq, item) {
                    Some(true) => return Some(true),
                    None => saw_unknown = true,
                    Some(false) => {}
                }
            }
            if saw_unknown { None } else { Some(false) }
        }
    }
}

impl Predicate {
    pub fn parse(sql: &str) -> Result<Self, String> {
        let toks = lex(sql)?;
        if toks.is_empty() { return Err("empty predicate".to_string()); }
        let mut p = Parser { toks, pos: 0 };
        let root = p.parse_or()?;
        if p.pos != p.toks.len() { return Err("trailing tokens".to_string()); }
        Ok(Self { root })
    }

    pub fn eval(&self, row: &Row) -> bool {
        eval_expr(&self.root, row) == Some(true)
    }
}
`,
    harness(seed, nonce = String(seed)) {
      const minAge = seed === 1 ? 21 : 30;
      return `mod solution;
use std::collections::HashMap;
use solution::{Cell, Predicate};
fn main() {
    let pred = Predicate::parse("(age >= ${minAge} AND role IN ('admin', 'sre')) OR (vip = true AND deleted_at IS NULL)").unwrap();
    let mut r1 = HashMap::new();
    r1.insert("age".into(), Cell::Int(${minAge}));
    r1.insert("role".into(), Cell::Str("sre".into()));
    r1.insert("vip".into(), Cell::Null);
    assert!(pred.eval(&r1));
    let mut r2 = HashMap::new();
    r2.insert("age".into(), Cell::Null);
    r2.insert("role".into(), Cell::Str("user".into()));
    r2.insert("vip".into(), Cell::Bool(true));
    r2.insert("deleted_at".into(), Cell::Null);
    assert!(pred.eval(&r2));
    let not_null = Predicate::parse("NOT (age = 10)").unwrap();
    assert!(!not_null.eval(&r2)); // NOT Unknown => Unknown => false
    assert!(Predicate::parse("age = ").is_err());
    println!("PASS:${nonce}");
}
`;
    },
  },
];
