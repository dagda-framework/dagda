use tauri::{WebviewUrl, WebviewWindowBuilder};

// BENCH_WINDOWS counters (default 1), on the grid every benchmark app uses:
// 4 per row, 380 by 240 points apart.
fn main() {
    let count = std::env::var("BENCH_WINDOWS")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .unwrap_or(1)
        .clamp(1, 32);
    tauri::Builder::default()
        .setup(move |app| {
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
