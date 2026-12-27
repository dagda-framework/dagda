const { app, BrowserWindow } = require("electron");
const path = require("node:path");

// BENCH_WINDOWS counters (default 1), on the grid every benchmark app uses:
// 4 per row, 380 by 240 points apart.
const count = Math.min(Math.max(parseInt(process.env.BENCH_WINDOWS || "1", 10) || 1, 1), 32);

app.whenReady().then(() => {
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
