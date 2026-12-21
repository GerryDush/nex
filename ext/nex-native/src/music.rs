//! Local music import: which files are audio, a folder's audio files, and
//! the tags a music library lists a track by (ID3v2 and ID3v1 on MP3,
//! Vorbis comments and pictures on FLAC, cover art on MP4/M4A). Embedded
//! cover art is written once to the cache directory and its path
//! returned; anything unreadable falls back to the file's name and no
//! cover.
//!
//! Reading tags is best effort: a damaged or unknown tag never keeps a
//! track out of the library.

use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use encoding_rs::{GB18030, UTF_16BE, UTF_16LE};
use serde::Serialize;

/// The file extensions a library imports, checked without case.
pub const AUDIO_EXTENSIONS: &[&str] = &[
    "mp3", "m4a", "aac", "wav", "flac", "aiff", "aif", "caf", "mp4", "ogg", "oga", "opus",
];

/// The most files one folder import takes in.
const MAX_FOLDER_FILES: usize = 2000;

/// The most of an ID3v2 tag read into memory (cover art can make it big).
const MAX_ID3_BYTES: u64 = 8 << 20;

/// The largest embedded picture kept.
const MAX_COVER_BYTES: usize = 8 << 20;

/// One imported track's tags, as TSX reads them.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct TrackMeta {
    pub path: String,
    pub title: String,
    pub artist: String,
    pub album: String,
    /// The cached cover image's path, when the file has embedded art.
    pub cover: Option<String>,
}

/// Whether `path` names an audio file this app imports.
pub fn is_audio_file(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .is_some_and(|ext| AUDIO_EXTENSIONS.iter().any(|x| x.eq_ignore_ascii_case(ext)))
}

/// The audio files under `roots` (files kept as they are, folders walked
/// without hidden entries or symbol links), sorted by path.
pub fn collect_audio_files(roots: &[PathBuf]) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for root in roots {
        if root.is_file() {
            if is_audio_file(root) {
                push_unique(&mut out, root);
            }
            continue;
        }
        if !root.is_dir() {
            continue;
        }
        walk(root, &mut out);
        if out.len() >= MAX_FOLDER_FILES {
            break;
        }
    }
    out.sort_by(|a, b| a.to_lowercase().cmp(&b.to_lowercase()).then_with(|| a.cmp(b)));
    out
}

fn walk(root: &Path, out: &mut Vec<String>) {
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else { continue };
        let mut names: Vec<PathBuf> = entries.filter_map(|e| e.ok().map(|e| e.path())).collect();
        names.sort();
        for path in names {
            if out.len() >= MAX_FOLDER_FILES {
                return;
            }
            let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("");
            if name.starts_with('.') {
                continue;
            }
            let Ok(ft) = std::fs::symlink_metadata(&path).map(|m| m.file_type()) else { continue };
            if ft.is_dir() {
                stack.push(path);
            } else if ft.is_file() && is_audio_file(&path) {
                push_unique(out, &path);
            }
        }
    }
}

fn push_unique(out: &mut Vec<String>, path: &Path) {
    if let Some(text) = path.to_str() {
        if !out.iter().any(|p| p == text) {
            out.push(text.to_owned());
        }
    }
}

/// `path`'s tags; `title` falls back to the file's name (without its
/// extension) when the file has none or cannot be read.
pub fn track_meta(path: &str) -> TrackMeta {
    let p = Path::new(path);
    let stem = p.file_stem().and_then(|s| s.to_str()).unwrap_or(path).trim().to_owned();
    let mut tags = Tags::default();
    if let Ok(mut file) = File::open(p) {
        tags.read(&mut file);
    }
    let clean = |s: Option<String>| s.map(|v| v.trim_matches('\0').trim().to_owned()).filter(|v| !v.is_empty());
    let cover = tags.cover.as_ref().and_then(|(_, bytes)| save_cover(bytes));
    TrackMeta {
        path: path.to_owned(),
        title: clean(tags.title).unwrap_or(stem),
        artist: clean(tags.artist).unwrap_or_default(),
        album: clean(tags.album).unwrap_or_default(),
        cover,
    }
}

// --- Cover cache -------------------------------------------------------------

fn cover_cache_dir() -> Option<PathBuf> {
    let env = |key: &str| std::env::var_os(key);
    if cfg!(target_os = "macos") {
        env("HOME").map(|h| PathBuf::from(h).join("Library/Caches/com.huacnlee.nex/covers"))
    } else if cfg!(windows) {
        env("LOCALAPPDATA")
            .map(|d| PathBuf::from(d).join("Nex/covers"))
            .or_else(|| env("APPDATA").map(|d| PathBuf::from(d).join("Nex/covers")))
    } else {
        env("XDG_CACHE_HOME")
            .map(|d| PathBuf::from(d).join("nex/covers"))
            .or_else(|| env("HOME").map(|h| PathBuf::from(h).join(".cache/nex/covers")))
    }
}

fn image_extension(data: &[u8]) -> Option<&'static str> {
    if data.len() >= 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF {
        Some("jpg")
    } else if data.len() >= 8 && &data[..8] == b"\x89PNG\r\n\x1a\n" {
        Some("png")
    } else if data.len() >= 12 && &data[..4] == b"RIFF" && &data[8..12] == b"WEBP" {
        Some("webp")
    } else if data.len() >= 12 && &data[4..8] == b"ftyp" && matches!(&data[8..12], b"heic" | b"mif1" | b"heix") {
        Some("heic")
    } else {
        None
    }
}

/// Writes `data` to the cache (named by its content, so an album's shared
/// cover is stored once) and returns its path.
fn save_cover(data: &[u8]) -> Option<String> {
    if data.is_empty() || data.len() > MAX_COVER_BYTES {
        return None;
    }
    let ext = image_extension(data)?;
    let dir = cover_cache_dir()?;
    let path = dir.join(format!("cover-{:016x}.{ext}", fnv1a(data)));
    if !path.is_file() {
        std::fs::create_dir_all(&dir).ok()?;
        std::fs::write(&path, data).ok()?;
    }
    path.to_str().map(|s| s.to_owned())
}

fn fnv1a(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in bytes {
        hash ^= u64::from(b);
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
    hash
}

// --- Tags --------------------------------------------------------------------

#[derive(Debug, Default)]
struct Tags {
    title: Option<String>,
    artist: Option<String>,
    album: Option<String>,
    lyrics: Option<String>,
    /// (picture type, encoded image bytes); type 3 is the front cover.
    cover: Option<(u8, Vec<u8>)>,
}

impl Tags {
    fn read(&mut self, file: &mut File) {
        let id3 = self.read_id3v2(file);
        if !id3 {
            let _ = self.read_vorbis(file);
        }
        if self.cover.is_none() || self.lyrics.is_none() {
            let _ = self.read_mp4(file);
        }
        // ID3v1 fills whatever ID3v2 left out.
        if self.title.is_none() || self.artist.is_none() || self.album.is_none() {
            self.read_id3v1(file);
        }
    }

    fn set(&mut self, key: &str, value: String) -> bool {
        let slot = match key {
            "title" if self.title.is_none() => &mut self.title,
            "artist" if self.artist.is_none() => &mut self.artist,
            "album" if self.album.is_none() => &mut self.album,
            _ => return false,
        };
        if value.trim().is_empty() {
            return false;
        }
        *slot = Some(value);
        true
    }

    fn set_cover(&mut self, kind: u8, bytes: &[u8]) {
        if bytes.is_empty() || bytes.len() > MAX_COVER_BYTES {
            return;
        }
        let replace = match &self.cover {
            None => true,
            Some((existing, _)) => *existing != 3 && kind == 3,
        };
        if replace {
            self.cover = Some((kind, bytes.to_vec()));
        }
    }

    /// Reads an ID3v2 tag at the start of `file`; false when there is none.
    fn read_id3v2(&mut self, file: &mut File) -> bool {
        if file.seek(SeekFrom::Start(0)).is_err() {
            return false;
        }
        let mut head = [0u8; 10];
        if file.read_exact(&mut head).is_err() || &head[..3] != b"ID3" {
            return false;
        }
        let major = head[3];
        let flags = head[5];
        let size = synchsafe(&head[6..10]) as u64;
        if !(2..=4).contains(&major) || size == 0 {
            return false;
        }
        let take = size.min(MAX_ID3_BYTES) as usize;
        let mut body = vec![0u8; take];
        if file.read_exact(&mut body).is_err() {
            return false;
        }
        let mut at = 0usize;
        // Extended header (v2.3/v2.4): its size, then its bytes.
        if flags & 0x40 != 0 && body.len() >= 4 {
            let ext = if major >= 4 {
                synchsafe(&body[0..4]) as usize
            } else {
                u32::from_be_bytes([body[0], body[1], body[2], body[3]]) as usize
            };
            at = at.saturating_add(4).saturating_add(ext);
        }
        while at < body.len() {
            if body[at] == 0 {
                break;
            }
            let (id, payload_range) = if major == 2 {
                if at + 6 > body.len() {
                    break;
                }
                let id = String::from_utf8_lossy(&body[at..at + 3]).into_owned();
                let len = ((body[at + 3] as usize) << 16) | ((body[at + 4] as usize) << 8) | body[at + 5] as usize;
                let start = at + 6;
                let end = start.saturating_add(len).min(body.len());
                at = end;
                (id, start..end)
            } else {
                if at + 10 > body.len() {
                    break;
                }
                let id = String::from_utf8_lossy(&body[at..at + 4]).into_owned();
                let len = if major >= 4 {
                    synchsafe(&body[at + 4..at + 8])
                } else {
                    u32::from_be_bytes([body[at + 4], body[at + 5], body[at + 6], body[at + 7]]) as usize
                };
                let start = at + 10;
                let end = start.saturating_add(len).min(body.len());
                // A frame size of zero would loop forever.
                if len == 0 {
                    break;
                }
                at = end;
                (id, start..end)
            };
            let payload = &body[payload_range];
            match id.as_str() {
                "APIC" => {
                    if let Some((kind, bytes)) = parse_apic(payload) {
                        self.set_cover(kind, bytes);
                    }
                    continue;
                }
                "PIC" => {
                    if let Some((kind, bytes)) = parse_pic(payload) {
                        self.set_cover(kind, bytes);
                    }
                    continue;
                }
                "USLT" => {
                    if self.lyrics.is_none() {
                        if let Some(text) = parse_uslt(payload) {
                            self.lyrics = Some(text);
                        }
                    }
                    continue;
                }
                _ => {}
            }
            let key = match id.as_str() {
                "TIT2" | "TT2" => "title",
                "TPE1" | "TP1" => "artist",
                "TALB" | "TAL" => "album",
                _ => continue,
            };
            if let Some(text) = decode_id3_text(payload) {
                self.set(key, text);
            }
            if self.title.is_some() && self.artist.is_some() && self.album.is_some() && self.cover.is_some() {
                // Keep looking only for lyrics, which often sit at the end.
                if self.lyrics.is_some() {
                    break;
                }
            }
        }
        true
    }

    /// Reads VORBIS_COMMENT and PICTURE from a FLAC stream at the start of `file`.
    fn read_vorbis(&mut self, file: &mut File) -> bool {
        if file.seek(SeekFrom::Start(0)).is_err() {
            return false;
        }
        let mut magic = [0u8; 4];
        if file.read_exact(&mut magic).is_err() || &magic != b"fLaC" {
            return false;
        }
        loop {
            let mut header = [0u8; 4];
            if file.read_exact(&mut header).is_err() {
                return false;
            }
            let last = header[0] & 0x80 != 0;
            let kind = header[0] & 0x7f;
            let len = ((header[1] as usize) << 16) | ((header[2] as usize) << 8) | header[3] as usize;
            if kind == 4 && len <= (1 << 20) {
                let mut block = vec![0u8; len];
                if file.read_exact(&mut block).is_err() {
                    return false;
                }
                self.parse_vorbis_comment(&block);
            } else if kind == 6 && len <= MAX_COVER_BYTES {
                let mut block = vec![0u8; len];
                if file.read_exact(&mut block).is_err() {
                    return false;
                }
                self.parse_flac_picture(&block);
            } else if file.seek(SeekFrom::Current(len as i64)).is_err() {
                return false;
            }
            if last {
                return true;
            }
        }
    }

    fn parse_vorbis_comment(&mut self, block: &[u8]) {
        let mut at = 0usize;
        let u32le = |b: &[u8]| u32::from_le_bytes([b[0], b[1], b[2], b[3]]) as usize;
        if block.len() < 4 {
            return;
        }
        let vendor = u32le(&block[at..]);
        at = at.saturating_add(4).saturating_add(vendor);
        if at + 4 > block.len() {
            return;
        }
        let count = u32le(&block[at..]);
        at += 4;
        for _ in 0..count.min(10_000) {
            if at + 4 > block.len() {
                return;
            }
            let len = u32le(&block[at..]);
            at += 4;
            let end = at.saturating_add(len).min(block.len());
            if let Ok(entry) = std::str::from_utf8(&block[at..end]) {
                if let Some((k, v)) = entry.split_once('=') {
                    let key = match k.to_ascii_uppercase().as_str() {
                        "TITLE" => "title",
                        "ARTIST" | "ALBUMARTIST" => "artist",
                        "ALBUM" => "album",
                        "LYRICS" | "UNSYNCEDLYRICS" | "UNSYNCED LYRICS" | "LYRIC" | "LRC" | "SYNCEDLYRICS" | "SYNCED LYRICS" => {
                            if self.lyrics.is_none() && !v.trim().is_empty() {
                                self.lyrics = Some(v.to_owned());
                            }
                            continue;
                        }
                        _ => continue,
                    };
                    self.set(key, v.to_owned());
                }
            }
            at = end;
        }
    }

    fn parse_flac_picture(&mut self, block: &[u8]) {
        let u32be = |at: usize| -> Option<usize> {
            let b = block.get(at..at + 4)?;
            Some(u32::from_be_bytes([b[0], b[1], b[2], b[3]]) as usize)
        };
        let Some(kind) = u32be(0) else { return };
        let mut at = 4usize;
        let Some(mime_len) = u32be(at) else { return };
        at += 4 + mime_len;
        let Some(desc_len) = u32be(at) else { return };
        at += 4 + desc_len;
        at += 16; // width, height, depth, colors
        let Some(data_len) = u32be(at) else { return };
        at += 4;
        let Some(data) = block.get(at..at.saturating_add(data_len)) else { return };
        self.set_cover(kind.min(255) as u8, data);
    }

    /// Reads an ID3v1 tag from the last 128 bytes of `file`.
    fn read_id3v1(&mut self, file: &mut File) {
        let Ok(len) = file.seek(SeekFrom::End(0)) else { return };
        if len < 128 {
            return;
        }
        if file.seek(SeekFrom::Start(len - 128)).is_err() {
            return;
        }
        let mut tag = [0u8; 128];
        if file.read_exact(&mut tag).is_err() || &tag[..3] != b"TAG" {
            return;
        }
        let field = |range: std::ops::Range<usize>| {
            let bytes = &tag[range];
            let end = bytes.iter().position(|&b| b == 0).unwrap_or(bytes.len());
            String::from_utf8_lossy(&bytes[..end]).trim().to_owned()
        };
        self.set("title", field(3..33));
        self.set("artist", field(33..63));
        self.set("album", field(63..93));
    }

    /// Reads the cover art (`covr`) and lyrics (`©lyr`) of an MP4/M4A file.
    fn read_mp4(&mut self, file: &mut File) -> bool {
        let Ok(len) = file.seek(SeekFrom::End(0)) else { return false };
        if len < 16 {
            return false;
        }
        let mut found = false;
        if self.cover.is_none() {
            if let Some(bytes) = find_mp4_atom(file, 0, len, 0, b"covr") {
                self.set_cover(3, &bytes);
                found = true;
            }
        }
        if self.lyrics.is_none() {
            if let Some(bytes) = find_mp4_atom(file, 0, len, 0, b"\xa9lyr") {
                if let Some(text) = decode_free_text(&bytes) {
                    self.lyrics = Some(text);
                    found = true;
                }
            }
        }
        found
    }
}

fn decode_free_text(bytes: &[u8]) -> Option<String> {
    let text = if bytes.starts_with(&[0xFF, 0xFE]) {
        let units: Vec<u16> = bytes[2..].chunks_exact(2).map(|c| u16::from_le_bytes([c[0], c[1]])).take_while(|&u| u != 0).collect();
        String::from_utf16_lossy(&units)
    } else if bytes.starts_with(&[0xFE, 0xFF]) {
        let units: Vec<u16> = bytes[2..].chunks_exact(2).map(|c| u16::from_be_bytes([c[0], c[1]])).take_while(|&u| u != 0).collect();
        String::from_utf16_lossy(&units)
    } else {
        let end = bytes.iter().position(|&b| b == 0).unwrap_or(bytes.len());
        String::from_utf8_lossy(&bytes[..end]).into_owned()
    };
    let trimmed = text.trim_matches('\0');
    (!trimmed.trim().is_empty()).then(|| trimmed.to_owned())
}

/// An ID3v2 `USLT` frame: encoding, language (3 bytes), descriptor
/// (NUL-ended), then the lyrics text.
fn parse_uslt(payload: &[u8]) -> Option<String> {
    let (&encoding, rest) = payload.split_first()?;
    if rest.len() < 3 {
        return None;
    }
    let text_bytes = skip_description(&rest[3..], encoding)?;
    let text = match encoding {
        0 => text_bytes.iter().map(|&b| b as char).collect::<String>(),
        1 | 2 => {
            let (le, bytes) = if encoding == 1 && text_bytes.starts_with(&[0xFF, 0xFE]) {
                (true, &text_bytes[2..])
            } else if encoding == 1 && text_bytes.starts_with(&[0xFE, 0xFF]) {
                (false, &text_bytes[2..])
            } else {
                (encoding == 1, text_bytes)
            };
            let units: Vec<u16> = bytes
                .chunks_exact(2)
                .map(|c| if le { u16::from_le_bytes([c[0], c[1]]) } else { u16::from_be_bytes([c[0], c[1]]) })
                .collect();
            String::from_utf16_lossy(&units)
        }
        3 => String::from_utf8_lossy(text_bytes).into_owned(),
        _ => return None,
    };
    let trimmed = text.trim_end_matches('\0').trim();
    (!trimmed.is_empty()).then(|| trimmed.to_owned())
}

/// Decodes a lyrics sidecar. LRC/TTML files in the wild are often UTF-16
/// (with or without a BOM) or GBK/GB18030 rather than UTF-8.
fn decode_text(bytes: &[u8]) -> String {
    if bytes.starts_with(&[0xEF, 0xBB, 0xBF]) {
        return String::from_utf8_lossy(&bytes[3..]).trim_start_matches('\u{feff}').to_owned();
    }
    if bytes.starts_with(&[0xFF, 0xFE]) {
        return UTF_16LE.decode(&bytes[2..]).0.into_owned().trim_start_matches('\u{feff}').to_owned();
    }
    if bytes.starts_with(&[0xFE, 0xFF]) {
        return UTF_16BE.decode(&bytes[2..]).0.into_owned().trim_start_matches('\u{feff}').to_owned();
    }
    // UTF-16 without a BOM: ASCII characters leave every other byte zero.
    let probe = &bytes[..bytes.len().min(400)];
    let pairs = probe.len() / 2;
    if pairs >= 8 {
        let mut zero_even = 0usize;
        let mut zero_odd = 0usize;
        for i in 0..pairs {
            if probe[i * 2] == 0 { zero_even += 1; }
            if probe[i * 2 + 1] == 0 { zero_odd += 1; }
        }
        if zero_odd * 2 > pairs * 3 && zero_even * 8 < pairs {
            return UTF_16LE.decode(bytes).0.into_owned().trim_start_matches('\u{feff}').to_owned();
        }
        if zero_even * 2 > pairs * 3 && zero_odd * 8 < pairs {
            return UTF_16BE.decode(bytes).0.into_owned().trim_start_matches('\u{feff}').to_owned();
        }
    }
    if let Ok(text) = std::str::from_utf8(bytes) {
        return text.trim_start_matches('\u{feff}').to_owned();
    }
    // GB18030 is a superset of GBK/GB2312, the common legacy encoding for
    // Chinese lyrics files.
    let (text, _, _) = GB18030.decode(bytes);
    text.into_owned()
}

/// Looks for a lyrics sidecar next to `path` (same file stem), preferring
/// word-timed TTML/Enhanced LRC files; extensions are matched without case.
fn sibling_lyrics(p: &Path) -> Option<String> {
    let dir = p.parent()?;
    let stem = p.file_stem()?.to_str()?.to_lowercase();
    let entries = std::fs::read_dir(dir).ok()?;
    let mut found: Vec<(u8, std::path::PathBuf)> = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_file() { continue; }
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else { continue };
        let (base, ext) = match name.rsplit_once('.') {
            Some((b, e)) => (b, e.to_ascii_lowercase()),
            None => continue,
        };
        if base.to_lowercase() != stem { continue; }
        let rank = match ext.as_str() {
            "lrc" => 0u8,
            "ttml" => 1u8,
            "txt" => 2u8,
            _ => continue,
        };
        found.push((rank, path));
    }
    found.sort_by_key(|(rank, _)| *rank);
    for (_, path) in found {
        if let Ok(bytes) = std::fs::read(&path) {
            let text = decode_text(&bytes);
            if !text.trim().is_empty() {
                return Some(text);
            }
        }
    }
    None
}

/// Lyrics of `path`: a sidecar file beside it (`.lrc`, `.ttml` or `.txt`),
/// else the file's embedded lyrics (ID3v2 `USLT`, FLAC/Vorbis `LYRICS`,
/// MP4 `©lyr`). Sidecars may be UTF-8, UTF-16 or GBK/GB18030.
pub fn track_lyrics(path: &str) -> Option<String> {
    let p = Path::new(path);
    if let Some(text) = sibling_lyrics(p) {
        return Some(text);
    }
    let mut tags = Tags::default();
    if let Ok(mut file) = File::open(p) {
        tags.read(&mut file);
    }
    tags.lyrics.filter(|s| !s.trim().is_empty())
}

fn skip_description(bytes: &[u8], encoding: u8) -> Option<&[u8]> {
    if encoding == 1 || encoding == 2 {
        let mut i = 0usize;
        while i + 1 < bytes.len() {
            if bytes[i] == 0 && bytes[i + 1] == 0 {
                return bytes.get(i + 2..);
            }
            i += 2;
        }
        None
    } else {
        let end = bytes.iter().position(|&b| b == 0)?;
        bytes.get(end + 1..)
    }
}

/// An ID3v2.3/2.4 `APIC` frame: encoding, MIME (NUL-ended), picture type,
/// description (NUL-ended), then the image bytes.
fn parse_apic(payload: &[u8]) -> Option<(u8, &[u8])> {
    let (&encoding, rest) = payload.split_first()?;
    let mime_end = rest.iter().position(|&b| b == 0)?;
    let after_mime = rest.get(mime_end + 1..)?;
    let (&kind, after_kind) = after_mime.split_first()?;
    let data = skip_description(after_kind, encoding)?;
    (!data.is_empty()).then_some((kind, data))
}

/// An ID3v2.2 `PIC` frame: encoding, 3-byte format, picture type,
/// description (NUL-ended), then the image bytes.
fn parse_pic(payload: &[u8]) -> Option<(u8, &[u8])> {
    let (&encoding, rest) = payload.split_first()?;
    if rest.len() < 4 {
        return None;
    }
    let kind = rest[3];
    let data = skip_description(&rest[4..], encoding)?;
    (!data.is_empty()).then_some((kind, data))
}

/// Walks MP4 atoms under `start..end` looking for `target` (`covr` or
/// `©lyr`), then reads its `data` child (8 bytes of type/locale header
/// before the payload).
fn find_mp4_atom(file: &mut File, start: u64, end: u64, depth: u32, target: &[u8; 4]) -> Option<Vec<u8>> {
    if depth > 6 {
        return None;
    }
    let mut pos = start;
    while pos + 8 <= end {
        file.seek(SeekFrom::Start(pos)).ok()?;
        let mut head = [0u8; 8];
        file.read_exact(&mut head).ok()?;
        let mut size = u64::from(u32::from_be_bytes([head[0], head[1], head[2], head[3]]));
        let kind = [head[4], head[5], head[6], head[7]];
        let mut header_len = 8u64;
        if size == 1 {
            let mut large = [0u8; 8];
            file.read_exact(&mut large).ok()?;
            size = u64::from_be_bytes(large);
            header_len = 16;
        } else if size == 0 {
            size = end.saturating_sub(pos);
        }
        if size < header_len || pos.saturating_add(size) > end {
            break;
        }
        let content_start = pos + header_len;
        let content_end = pos + size;
        if &kind == target {
            if let Some(bytes) = find_mp4_data(file, content_start, content_end) {
                return Some(bytes);
            }
        } else if matches!(&kind, b"moov" | b"udta" | b"ilst" | b"trak" | b"mdia") {
            if let Some(bytes) = find_mp4_atom(file, content_start, content_end, depth + 1, target) {
                return Some(bytes);
            }
        } else if &kind == b"meta" && content_start + 4 <= content_end {
            if let Some(bytes) = find_mp4_atom(file, content_start + 4, content_end, depth + 1, target) {
                return Some(bytes);
            }
        }
        pos = content_end;
    }
    None
}

fn find_mp4_data(file: &mut File, start: u64, end: u64) -> Option<Vec<u8>> {
    let mut pos = start;
    while pos + 8 <= end {
        file.seek(SeekFrom::Start(pos)).ok()?;
        let mut head = [0u8; 8];
        file.read_exact(&mut head).ok()?;
        let size = u64::from(u32::from_be_bytes([head[0], head[1], head[2], head[3]]));
        let kind = &head[4..8];
        if size < 8 || pos.saturating_add(size) > end {
            break;
        }
        if kind == b"data" {
            let payload_start = pos + 16;
            let payload_end = pos + size;
            if payload_start > payload_end {
                return None;
            }
            let len = (payload_end - payload_start) as usize;
            if len == 0 || len > MAX_COVER_BYTES {
                return None;
            }
            let mut buf = vec![0u8; len];
            file.seek(SeekFrom::Start(payload_start)).ok()?;
            file.read_exact(&mut buf).ok()?;
            return Some(buf);
        }
        pos += size;
    }
    None
}

fn synchsafe(bytes: &[u8]) -> usize {
    bytes.iter().take(4).fold(0usize, |acc, &b| (acc << 7) | usize::from(b & 0x7f))
}

/// A text frame's text: encoding byte (0 Latin-1, 1 UTF-16 with BOM, 2
/// UTF-16BE, 3 UTF-8), then the bytes, ended at the first NUL.
fn decode_id3_text(payload: &[u8]) -> Option<String> {
    let (&encoding, rest) = payload.split_first()?;
    let text = match encoding {
        0 | 3 => {
            let end = rest.iter().position(|&b| b == 0).unwrap_or(rest.len());
            if encoding == 0 {
                rest[..end].iter().map(|&b| b as char).collect()
            } else {
                String::from_utf8_lossy(&rest[..end]).into_owned()
            }
        }
        1 | 2 => {
            let (le, bytes) = if encoding == 1 && rest.starts_with(&[0xFF, 0xFE]) {
                (true, &rest[2..])
            } else if encoding == 1 && rest.starts_with(&[0xFE, 0xFF]) {
                (false, &rest[2..])
            } else {
                (encoding == 1, rest)
            };
            let units: Vec<u16> = bytes
                .chunks_exact(2)
                .map(|c| if le { u16::from_le_bytes([c[0], c[1]]) } else { u16::from_be_bytes([c[0], c[1]]) })
                .take_while(|&u| u != 0)
                .collect();
            String::from_utf16_lossy(&units)
        }
        _ => return None,
    };
    let trimmed = text.trim_matches('\0').trim();
    (!trimmed.is_empty()).then(|| trimmed.to_owned())
}

/// C entry points the SwiftUI music store calls on macOS: tag and lyrics
/// reads run on a background queue in Swift, so they call these directly.
#[cfg(target_os = "macos")]
mod swift_ffi {
    use std::ffi::{CStr, CString, c_char};
    use std::path::Path;

    use super::{TrackMeta, track_lyrics, track_meta};

    fn to_c_string(text: &str) -> *mut c_char {
        let clean: String = text.chars().filter(|&c| c != '\0').collect();
        CString::new(clean).map(CString::into_raw).unwrap_or(std::ptr::null_mut())
    }

    /// Reads the tags of the audio files at the paths in the JSON array
    /// `paths_json` that exist, as the JSON array `[{ path, title, artist,
    /// album, cover }]`: `null` when the argument is not a JSON string array.
    #[unsafe(no_mangle)]
    pub extern "C" fn nex_music_metadata_json(paths_json: *const c_char) -> *mut c_char {
        if paths_json.is_null() {
            return std::ptr::null_mut();
        }
        // SAFETY: Swift passes a NUL-terminated string alive for the call.
        let Ok(text) = (unsafe { CStr::from_ptr(paths_json) }).to_str() else {
            return std::ptr::null_mut();
        };
        let Ok(paths) = serde_json::from_str::<Vec<String>>(text) else {
            return std::ptr::null_mut();
        };
        let metas: Vec<TrackMeta> = paths
            .into_iter()
            .filter(|p| Path::new(p).is_file())
            .map(|p| track_meta(&p))
            .collect();
        match serde_json::to_string(&metas) {
            Ok(json) => to_c_string(&json),
            Err(_) => std::ptr::null_mut(),
        }
    }

    /// The lyrics of the audio file at `path` (sidecar or embedded), as a
    /// NUL-terminated UTF-8 string, or `null` when it has none.
    #[unsafe(no_mangle)]
    pub extern "C" fn nex_music_lyrics_text(path: *const c_char) -> *mut c_char {
        if path.is_null() {
            return std::ptr::null_mut();
        }
        // SAFETY: Swift passes a NUL-terminated string alive for the call.
        let Ok(path) = (unsafe { CStr::from_ptr(path) }).to_str() else {
            return std::ptr::null_mut();
        };
        match track_lyrics(path) {
            Some(text) => to_c_string(&text),
            None => std::ptr::null_mut(),
        }
    }

    /// Frees a string returned by `nex_music_metadata_json` or
    /// `nex_music_lyrics_text`.
    #[unsafe(no_mangle)]
    pub extern "C" fn nex_music_free_string(ptr: *mut c_char) {
        if !ptr.is_null() {
            // SAFETY: the pointer came from `CString::into_raw` above.
            unsafe { drop(CString::from_raw(ptr)) };
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp(name: &str, bytes: &[u8]) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("nex-music-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join(name);
        std::fs::write(&path, bytes).unwrap();
        path
    }

    #[test]
    fn an_id3v2_tag_gives_the_track_its_fields() {
        // ID3v2.3 with TIT2 (UTF-8), TPE1 (Latin-1) and TALB (UTF-16LE).
        let mut body = Vec::new();
        let mut frame = |id: &[u8; 4], payload: &[u8]| {
            body.extend_from_slice(id);
            body.extend_from_slice(&(payload.len() as u32).to_be_bytes());
            body.extend_from_slice(&[0, 0]);
            body.extend_from_slice(payload);
        };
        let mut title = vec![3];
        title.extend_from_slice("夜曲".as_bytes());
        frame(b"TIT2", &title);
        let mut artist = vec![0];
        artist.extend_from_slice(b"Jay");
        frame(b"TPE1", &artist);
        let mut album = vec![1, 0xFF, 0xFE];
        for unit in "十一月的萧邦".encode_utf16() {
            album.extend_from_slice(&unit.to_le_bytes());
        }
        frame(b"TALB", &album);
        let mut tag = b"ID3\x03\x00\x00".to_vec();
        let size = body.len();
        tag.extend_from_slice(&[
            ((size >> 21) & 0x7f) as u8,
            ((size >> 14) & 0x7f) as u8,
            ((size >> 7) & 0x7f) as u8,
            (size & 0x7f) as u8,
        ]);
        tag.extend_from_slice(&body);
        let path = temp("id3.mp3", &tag);
        let meta = track_meta(path.to_str().unwrap());
        assert_eq!(meta.title, "夜曲");
        assert_eq!(meta.artist, "Jay");
        assert_eq!(meta.album, "十一月的萧邦");
        assert_eq!(meta.cover, None);
    }

    #[test]
    fn apic_cover_bytes_are_parsed() {
        let png = b"\x89PNG\r\n\x1a\nfake-image-bytes";
        let mut payload = vec![0u8];
        payload.extend_from_slice(b"image/png\0");
        payload.push(3);
        payload.push(0);
        payload.extend_from_slice(png);
        let (kind, data) = parse_apic(&payload).unwrap();
        assert_eq!(kind, 3);
        assert_eq!(data, png);
    }

    #[test]
    fn uslt_lyrics_are_parsed() {
        let mut payload = vec![3];
        payload.extend_from_slice(b"eng");
        payload.push(0);
        payload.extend_from_slice("[00:01.00]Hello\n[00:02.50]World".as_bytes());
        let text = parse_uslt(&payload).unwrap();
        assert_eq!(text, "[00:01.00]Hello\n[00:02.50]World");
    }

    #[test]
    fn a_file_without_tags_uses_its_name() {
        let path = temp("My Song.mp3", b"not really audio");
        let meta = track_meta(path.to_str().unwrap());
        assert_eq!(meta.title, "My Song");
        assert_eq!(meta.artist, "");
        assert_eq!(meta.album, "");
        assert_eq!(meta.cover, None);
    }

    #[test]
    fn lyrics_sidecar_encodings_decode() {
        let utf16: Vec<u8> = [0xFF, 0xFE]
            .into_iter()
            .chain("[00:01.00]你好".encode_utf16().flat_map(|u| u.to_le_bytes()))
            .collect();
        assert_eq!(decode_text(&utf16), "[00:01.00]你好");
        // GBK/GB18030 bytes for "你好"
        assert_eq!(decode_text(&[0xC4, 0xE3, 0xBA, 0xC3]), "你好");
    }

    #[test]
    fn flac_vorbis_comment_lyrics_keys_are_read() {
        for key in ["LYRICS", "UNSYNCEDLYRICS", "UNSYNCED LYRICS", "LRC"] {
            let entry = format!("{key}=[00:01.00]Hello");
            let mut block = Vec::new();
            block.extend_from_slice(&0u32.to_le_bytes()); // vendor length
            block.extend_from_slice(&1u32.to_le_bytes()); // comment count
            block.extend_from_slice(&(entry.len() as u32).to_le_bytes());
            block.extend_from_slice(entry.as_bytes());
            let mut tags = Tags::default();
            tags.parse_vorbis_comment(&block);
            assert_eq!(tags.lyrics.as_deref(), Some("[00:01.00]Hello"), "key {key}");
        }
    }

    #[test]
    fn only_audio_extensions_are_imported() {
        assert!(is_audio_file(Path::new("/a/b.MP3")));
        assert!(is_audio_file(Path::new("/a/b.flac")));
        assert!(!is_audio_file(Path::new("/a/b.txt")));
        assert!(!is_audio_file(Path::new("/a/b")));
    }
}
