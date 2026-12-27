use tauri::{WebviewUrl, WebviewWindowBuilder};

fn env_or(key: &str, default: &str) -> String {
    std::env::var(key).unwrap_or_else(|_| default.to_string())
}

// BENCH_WINDOWS counters (default 1), on the grid every benchmark app uses:
// 4 per row, 380 by 240 points apart. With BENCH_SCENE=list, one 480 by 640
// window with list.html instead; BENCH_LIST, BENCH_ROWS and BENCH_SCROLL_*
// become its query string.
fn main() {
    let count = std::env::var("BENCH_WINDOWS")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .unwrap_or(1)
        .clamp(1, 32);
    let list = std::env::var("BENCH_SCENE").as_deref() == Ok("list");
    tauri::Builder::default()
        .setup(move |app| {
            if list {
                let query = format!(
                    "list.html?mode={}&rows={}&at={}&dur={}&speed={}",
                    env_or("BENCH_LIST", "dom"),
                    env_or("BENCH_ROWS", "10000"),
                    env_or("BENCH_SCROLL_AT_MS", "0"),
                    env_or("BENCH_SCROLL_MS", "5000"),
                    env_or("BENCH_SCROLL_PX_S", "4000"),
                );
                WebviewWindowBuilder::new(app, "list", WebviewUrl::App(query.into()))
                    .title("Tauri — List")
                    .inner_size(480.0, 640.0)
                    .position(40.0, 60.0)
                    .build()?;
                return Ok(());
            }
            for i in 0..count {
                WebviewWindowBuilder::new(app, format!("w{i}"), WebviewUrl::App("index.html".into()))
                    .title("Tauri — Counter")
                    .inner_size(360.0, 180.0)
                    .position(40.0 + (i % 4) as f64 * 380.0, 60.0 + (i / 4) as f64 * 240.0)
                    .build()?;
            }
            Ok(())
        })
        .run(tauri::generate_context!())
        .expect("error while running tauri application");
}
