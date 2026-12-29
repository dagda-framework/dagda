const { app, BrowserWindow } = require("electron");
const path = require("node:path");

// BENCH_WINDOWS counters (default 1), on the grid every benchmark app uses:
// 4 per row, 380 by 240 points apart. With BENCH_SCENE=list, one 480 by 640
// window with list.html instead; BENCH_LIST, BENCH_ROWS and BENCH_SCROLL_*
// become its query string.
const count = Math.min(Math.max(parseInt(process.env.BENCH_WINDOWS || "1", 10) || 1, 1), 32);

function listQuery() {
  const env = process.env;
  return {
    mode: env.BENCH_LIST || "dom",
    rows: env.BENCH_ROWS || "10000",
    at: env.BENCH_SCROLL_AT_MS || "0",
    dur: env.BENCH_SCROLL_MS || "5000",
    speed: env.BENCH_SCROLL_PX_S || "4000",
  };
}

app.whenReady().then(() => {
  if (process.env.BENCH_SCENE === "list") {
    const win = new BrowserWindow({ width: 480, height: 640, x: 40, y: 60, title: "Electron — List" });
    win.loadFile(path.join(__dirname, "list.html"), { query: listQuery() });
    return;
  }
  for (let i = 0; i < count; i++) {
    const win = new BrowserWindow({
      width: 360,
      height: 180,
      x: 40 + (i % 4) * 380,
      y: 60 + Math.floor(i / 4) * 240,
      title: "Electron — Counter",
    });
    win.loadFile(path.join(__dirname, "index.html"));
  }
});
app.on("window-all-closed", () => app.quit());
