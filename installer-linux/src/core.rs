//! Game discovery, download, install and launch. No UI code in here.
use sha2::{Digest, Sha256};
use std::{
    error::Error,
    fs,
    io::{Read, Write},
    path::{Path, PathBuf},
    process::{Command, Stdio},
};

pub type R<T> = Result<T, Box<dyn Error + Send + Sync>>;

pub const APP_ID: &str = "1783560";
const REPO: &str = "Bemno/Caretakers-Multiplayer";
// Same pinned UE4SS build as package.py in the repo root.
const UE4SS_URL: &str = "https://github.com/UE4SS-RE/RE-UE4SS/releases/download/v4.0.0/UE4SS_v4.0.0.zip";
const UE4SS_SHA256: &str = "251ad0d1381a241750e036f5918cbf2b5d7ec58ebc608cb2dd09d459d0c81e45";
const EXE: &str = "Voyage/Binaries/Win64/VoyageSteam-Win64-Shipping.exe";
const WIN64: &str = "Voyage/Binaries/Win64";
const MOD_DIR: &str = "Voyage/Binaries/Win64/ue4ss/Mods/CoopSync";

fn home() -> PathBuf {
    std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default()
}

// ---------------------------------------------------------------- Steam

/// All quoted strings of a Valve KeyValues (.vdf/.acf) file, unescaped, in order.
fn vdf_tokens(text: &str) -> Vec<String> {
    let (mut out, mut cur, mut inside, mut esc) = (vec![], String::new(), false, false);
    for c in text.chars() {
        if !inside {
            inside = c == '"';
        } else if esc {
            cur.push(c);
            esc = false;
        } else if c == '\\' {
            esc = true;
        } else if c == '"' {
            out.push(std::mem::take(&mut cur));
            inside = false;
        } else {
            cur.push(c);
        }
    }
    out
}

/// Value that follows `key` (case-insensitive) in a vdf file.
fn vdf_values(text: &str, key: &str) -> Vec<String> {
    let t = vdf_tokens(text);
    t.windows(2).filter(|w| w[0].eq_ignore_ascii_case(key)).map(|w| w[1].clone()).collect()
}

/// Steam's install folders: the path Steam records in ~/.steam/registry.vdf, then
/// the standard locations of the native, XDG and Flatpak Steam.
fn steam_roots() -> Vec<PathBuf> {
    let h = home();
    let mut c: Vec<PathBuf> = vec![];
    if let Ok(t) = fs::read_to_string(h.join(".steam/registry.vdf")) {
        c.extend(vdf_values(&t, "SteamPath").into_iter().map(PathBuf::from));
    }
    for rel in [".steam/steam", ".local/share/Steam", ".var/app/com.valvesoftware.Steam/.local/share/Steam"] {
        c.push(h.join(rel));
    }
    unique(c.into_iter().filter(|p| p.join("steamapps").is_dir()).collect())
}

fn unique(v: Vec<PathBuf>) -> Vec<PathBuf> {
    let mut out: Vec<PathBuf> = vec![];
    for p in v {
        let p = fs::canonicalize(&p).unwrap_or(p);
        if !out.contains(&p) {
            out.push(p);
        }
    }
    out
}

pub fn is_game(dir: &Path) -> bool {
    dir.join(EXE).is_file()
}

/// Reads Steam's library list, then checks the app manifest of the game in each library.
pub fn find_game() -> Option<PathBuf> {
    for root in steam_roots() {
        let list = ["steamapps/libraryfolders.vdf", "config/libraryfolders.vdf"]
            .iter()
            .find_map(|f| fs::read_to_string(root.join(f)).ok())
            .unwrap_or_default();
        let mut libs = vec![root.clone()];
        libs.extend(vdf_values(&list, "path").into_iter().map(PathBuf::from));
        for lib in unique(libs) {
            let acf = lib.join(format!("steamapps/appmanifest_{APP_ID}.acf"));
            let Ok(text) = fs::read_to_string(acf) else { continue };
            for name in vdf_values(&text, "installdir") {
                let dir = lib.join("steamapps/common").join(name);
                if is_game(&dir) {
                    return Some(dir);
                }
            }
        }
    }
    None
}

/// Accepts the folder with Voyage.exe, or the inner `Voyage` folder.
pub fn normalize_game_dir(dir: &Path) -> Option<PathBuf> {
    [Some(dir), dir.parent()].into_iter().flatten().find(|d| is_game(d)).map(Path::to_path_buf)
}

fn saved_path_file() -> PathBuf {
    let base = std::env::var_os("XDG_CONFIG_HOME").map(PathBuf::from).unwrap_or_else(|| home().join(".config"));
    base.join("caretakers-launcher/game_path")
}

pub fn load_saved_game() -> Option<PathBuf> {
    let p = PathBuf::from(fs::read_to_string(saved_path_file()).ok()?.trim());
    is_game(&p).then_some(p)
}

pub fn save_game(dir: &Path) {
    let f = saved_path_file();
    if let Some(d) = f.parent() {
        let _ = fs::create_dir_all(d);
    }
    let _ = fs::write(f, dir.to_string_lossy().as_bytes());
}

// ---------------------------------------------------------------- local state

pub struct Local {
    pub installed: bool,
    pub version: Option<String>,
}

pub fn local_state(game: &Path) -> Local {
    let m = game.join(MOD_DIR).join("Scripts");
    let version = fs::read_to_string(m.join("release.lua"))
        .ok()
        .and_then(|t| vdf_values_quoted(&t));
    Local { installed: m.join("main.lua").is_file() && game.join(WIN64).join("dwmapi.dll").is_file(), version }
}

/// release.lua is `return "0.2.29"`.
fn vdf_values_quoted(t: &str) -> Option<String> {
    vdf_tokens(t).into_iter().next()
}

fn ver(v: &str) -> Vec<u32> {
    v.trim_start_matches('v').split('.').map(|p| p.parse().unwrap_or(0)).collect()
}

pub fn is_newer(latest: &str, installed: &str) -> bool {
    ver(latest) > ver(installed)
}

// ---------------------------------------------------------------- network

#[derive(Clone)]
pub struct Release {
    pub version: String,
    url: String,
    sha256: Option<String>,
}

fn get(url: &str) -> R<ureq::http::Response<ureq::Body>> {
    Ok(ureq::get(url).header("User-Agent", "caretakers-linux-launcher").call()?)
}

pub fn latest_release() -> R<Release> {
    let body = get(&format!("https://api.github.com/repos/{REPO}/releases/latest"))?.into_body().read_to_string()?;
    let j: serde_json::Value = serde_json::from_str(&body)?;
    let tag = j["tag_name"].as_str().ok_or("no tag_name")?;
    let asset = j["assets"]
        .as_array()
        .and_then(|a| a.iter().find(|a| a["name"].as_str().is_some_and(|n| n.ends_with("-manual.zip"))))
        .ok_or("release has no manual zip")?;
    Ok(Release {
        version: tag.trim_start_matches('v').to_string(),
        url: asset["browser_download_url"].as_str().ok_or("no download url")?.to_string(),
        sha256: asset["digest"].as_str().and_then(|d| d.strip_prefix("sha256:")).map(str::to_lowercase),
    })
}

fn sha256_file(p: &Path) -> R<String> {
    let mut f = fs::File::open(p)?;
    let (mut h, mut buf) = (Sha256::new(), vec![0u8; 1 << 16]);
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            return Ok(format!("{:x}", h.finalize()));
        }
        h.update(&buf[..n]);
    }
}

fn cache_dir() -> PathBuf {
    let base = std::env::var_os("XDG_CACHE_HOME").map(PathBuf::from).unwrap_or_else(|| home().join(".cache"));
    base.join("caretakers-launcher")
}

/// Downloads to the cache (reusing a file that already matches `sha`), checks the hash, reports 0..1.
fn download(url: &str, sha: Option<&str>, progress: &dyn Fn(f32)) -> R<PathBuf> {
    let dir = cache_dir();
    fs::create_dir_all(&dir)?;
    let dest = dir.join(url.rsplit('/').next().unwrap_or("download"));
    if let Some(s) = sha {
        if dest.is_file() && sha256_file(&dest)? == s {
            return Ok(dest);
        }
    }
    let resp = get(url)?;
    let total: f32 = resp.headers().get("content-length").and_then(|v| v.to_str().ok()).and_then(|v| v.parse().ok()).unwrap_or(0.0);
    let mut r = resp.into_body().into_reader();
    let part = dest.with_extension("part");
    let mut f = fs::File::create(&part)?;
    let (mut h, mut buf, mut done) = (Sha256::new(), vec![0u8; 1 << 16], 0f32);
    loop {
        let n = r.read(&mut buf)?;
        if n == 0 {
            break;
        }
        f.write_all(&buf[..n])?;
        h.update(&buf[..n]);
        done += n as f32;
        if total > 0.0 {
            progress((done / total).min(1.0));
        }
    }
    drop(f);
    if let Some(s) = sha {
        if format!("{:x}", h.finalize()) != s {
            let _ = fs::remove_file(&part);
            return Err("Checksum mismatch, download discarded".into());
        }
    }
    fs::rename(&part, &dest)?;
    Ok(dest)
}

// ---------------------------------------------------------------- install

fn extract(zip: &Path, game: &Path, keep: &dyn Fn(&str, &Path) -> bool) -> R<()> {
    let mut z = zip::ZipArchive::new(fs::File::open(zip)?)?;
    for i in 0..z.len() {
        let mut e = z.by_index(i)?;
        let Some(rel) = e.enclosed_name() else { continue }; // rejects ../ and absolute paths
        let name = rel.to_string_lossy().replace('\\', "/");
        let out = game.join(&rel);
        if e.is_dir() {
            continue;
        }
        if !keep(&name, &out) {
            continue;
        }
        if let Some(d) = out.parent() {
            fs::create_dir_all(d)?;
        }
        let _ = fs::remove_file(&out);
        std::io::copy(&mut e, &mut fs::File::create(out)?)?;
    }
    Ok(())
}

/// Wine ignores a native dwmapi.dll unless told otherwise. Writes the override into the
/// game's Proton prefix. Returns false if there is no prefix yet (game never started).
fn set_dll_override(game: &Path) -> R<bool> {
    let steamapps = game.parent().and_then(Path::parent).filter(|p| p.file_name().is_some_and(|n| n == "steamapps"));
    let Some(steamapps) = steamapps else { return Ok(false) };
    let reg = steamapps.join("compatdata").join(APP_ID).join("pfx/user.reg");
    let Ok(text) = fs::read_to_string(&reg) else { return Ok(false) };
    let hdr = r"[Software\\Wine\\DllOverrides]";
    let want = r#""dwmapi"="native,builtin""#;
    let mut lines: Vec<String> = text.lines().map(String::from).collect();
    if let Some(i) = lines.iter().position(|l| l.starts_with(hdr)) {
        let mut found = false;
        let mut j = i + 1;
        while j < lines.len() && !lines[j].starts_with('[') {
            if lines[j].to_lowercase().starts_with("\"dwmapi\"=") {
                lines[j] = want.into();
                found = true;
            }
            j += 1;
        }
        if !found {
            let mut k = i + 1;
            while k < lines.len() && lines[k].starts_with('#') {
                k += 1;
            }
            lines.insert(k, want.into());
        }
    } else {
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
        lines.extend([String::new(), format!("{hdr} {now}"), format!("#time=0"), want.into()]);
    }
    let new = lines.join("\n") + "\n";
    if new != text {
        let bak = reg.with_extension("reg.bak-caretakers");
        if !bak.exists() {
            fs::copy(&reg, bak)?;
        }
        fs::write(&reg, new)?;
    }
    Ok(true)
}

pub struct Outcome {
    /// False when the Proton prefix does not exist yet and the override could not be set.
    pub override_set: bool,
}

/// Installs or updates UE4SS and the mod. `progress` gets (0..1, step label key).
pub fn install(game: &Path, rel: &Release, progress: &(dyn Fn(f32, &'static str) + Sync)) -> R<Outcome> {
    progress(0.0, "step_ue4ss");
    let ue = download(UE4SS_URL, Some(UE4SS_SHA256), &|p| progress(p * 0.25, "step_ue4ss"))?;
    progress(0.25, "step_mod");
    let zip = download(&rel.url, rel.sha256.as_deref(), &|p| progress(0.25 + p * 0.45, "step_mod"))?;

    progress(0.75, "step_files");
    // UE4SS: the loader and core DLL are always replaced, config and bundled mods only if missing.
    extract(&ue, &game.join(WIN64), &|name, out| {
        let n = name.to_lowercase();
        n == "dwmapi.dll" || n == "ue4ss/ue4ss.dll" || !out.exists()
    })?;
    // Scripts renamed or removed in a newer version must not linger.
    let mod_dir = game.join(MOD_DIR);
    if let Ok(rd) = fs::read_dir(mod_dir.join("Scripts")) {
        for f in rd.flatten().filter(|f| f.path().extension().is_some_and(|e| e == "lua")) {
            let _ = fs::remove_file(f.path());
        }
    }
    let _ = fs::remove_dir_all(mod_dir.join("coopnet"));
    // update.ini would enable the in-game updater, which runs the Windows installer: leave it out.
    extract(&zip, game, &|name, _| name.starts_with("Voyage/") && !name.ends_with("/update.ini"))?;

    progress(0.95, "step_wine");
    let override_set = set_dll_override(game)?;
    progress(1.0, "step_done");
    Ok(Outcome { override_set })
}

pub fn launch() -> R<()> {
    let run = |c: &mut Command| c.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn();
    let uri = format!("steam://rungameid/{APP_ID}");
    run(Command::new("xdg-open").arg(&uri))
        .or_else(|_| run(Command::new("steam").arg(&uri)))
        .map(|_| ())
        .map_err(|e| format!("Could not start Steam: {e}").into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn vdf_and_versions() {
        let v = vdf_values("\"libraryfolders\" { \"0\" { \"path\"\t\t\"/a/b\" } \"1\" { \"path\" \"/c\\\\d\" } }", "path");
        assert_eq!(v, ["/a/b", "/c\\d"]);
        assert!(is_newer("0.2.30", "0.2.29") && !is_newer("0.2.29", "0.2.29") && is_newer("0.10.0", "0.9.9"));
    }

    /// Network test against the real latest release, in a throw-away fake game folder.
    #[test]
    #[ignore]
    fn install_into_fake_game() {
        let root = std::env::temp_dir().join(format!("lc-test-{}/steamapps", std::process::id()));
        let game = root.join("common/Voyage");
        fs::create_dir_all(game.join("Voyage/Binaries/Win64")).unwrap();
        fs::write(game.join(EXE), b"x").unwrap();
        let pfx = root.join(format!("compatdata/{APP_ID}/pfx"));
        fs::create_dir_all(&pfx).unwrap();
        fs::write(pfx.join("user.reg"), "WINE REGISTRY Version 2\n\n[Software\\\\Wine\\\\DllOverrides] 1\n#time=1\n\"foo\"=\"builtin\"\n").unwrap();
        let rel = latest_release().unwrap();
        let out = install(&game, &rel, &|_, _| {}).unwrap();
        assert!(out.override_set);
        let l = local_state(&game);
        assert!(l.installed);
        assert_eq!(l.version.as_deref(), Some(rel.version.as_str()));
        assert!(!game.join(MOD_DIR).join("update.ini").exists());
        assert!(game.join(WIN64).join("ue4ss/UE4SS.dll").is_file());
        let reg = fs::read_to_string(pfx.join("user.reg")).unwrap();
        assert!(reg.contains("\"dwmapi\"=\"native,builtin\""), "{reg}");
        install(&game, &rel, &|_, _| {}).unwrap(); // update/reinstall path
        println!("{reg}");
        fs::remove_dir_all(root.parent().unwrap()).unwrap();
    }
}
