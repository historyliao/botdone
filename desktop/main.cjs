const { app, BrowserWindow, dialog, shell, Menu } = require("electron");
const { spawn } = require("node:child_process");
const path = require("node:path");
const os = require("node:os");
let window,
  server,
  quitting = false,
  origin = "",
  bootTimer;
app.setName("botdone");
app.setPath("userData", path.join(app.getPath("appData"), "botdone"));
if (!app.requestSingleInstanceLock()) {
  app.quit();
} else {
  const show = () => {
    if (window) {
      window.show();
      window.focus();
    }
  };
  app.on("second-instance", show);
  app.on("activate", show);
  app.on("window-all-closed", () => {});
  process.on("SIGTERM", () => app.quit());
  process.on("SIGINT", () => app.quit());
  app.on("before-quit", (event) => {
    if (quitting) return;
    event.preventDefault();
    quitting = true;
    clearTimeout(bootTimer);
    if (server?.pid && server.exitCode === null) {
      server.once("exit", () => app.quit());
      server.kill("SIGTERM");
      setTimeout(() => {
        server.kill("SIGKILL");
        app.quit();
      }, 6500).unref();
    } else app.quit();
  });
  app.whenReady().then(() => {
    const root = path.resolve(__dirname, "..");
    const resources = app.isPackaged
      ? process.resourcesPath
      : path.join(root, ".build");
    const binary = app.isPackaged
      ? path.join(resources, "botdone-server")
      : path.join(resources, "server", "botdone-server");
    const web = app.isPackaged
      ? path.join(resources, "web")
      : path.join(root, "web", "dist");
    const daemon = path.join(resources, "botdoned");
    Menu.setApplicationMenu(
      Menu.buildFromTemplate([
        {
          label: "botdone",
          submenu: [
            { role: "about" },
            { type: "separator" },
            { label: "显示 botdone", click: show },
            { role: "hide" },
            { role: "hideOthers" },
            { role: "unhide" },
            { type: "separator" },
            { role: "quit" },
          ],
        },
        { role: "editMenu" },
        { role: "viewMenu" },
        { role: "windowMenu" },
      ]),
    );
    let buffer = "",
      diagnostic = "",
      ready = false;
    const args = [
      "--web",
      web,
      "--resources",
      daemon,
      "--parent-pid",
      String(process.pid),
    ];
    if (process.env.BOTDONE_DATABASE)
      args.push("--database", process.env.BOTDONE_DATABASE, "--legacy", "");
    server = spawn(binary, args, {
      cwd: os.homedir(),
      stdio: ["ignore", "pipe", "pipe"],
    });
    const fail = (message) => {
      if (quitting) return;
      dialog.showErrorBox("botdone 启动失败", message);
      app.quit();
    };
    bootTimer = setTimeout(
      () =>
        fail(
          "业务后端启动超时。请检查旧版是否已退出，或使用相同数据库的 Server 是否仍在运行。",
        ),
      30000,
    );
    server.on("error", (e) => fail(e.message));
    server.stderr.on("data", (data) => {
      diagnostic = (diagnostic + data.toString()).slice(-10000);
    });
    server.on("exit", () => {
      if (!quitting)
        fail(diagnostic || "业务后端意外退出。远端任务不会被自动重发。");
    });
    server.stdout.on("data", (data) => {
      buffer += data.toString();
      for (;;) {
        const split = buffer.indexOf("\n");
        if (split < 0) break;
        const line = buffer.slice(0, split);
        buffer = buffer.slice(split + 1);
        let value;
        try {
          value = JSON.parse(line);
        } catch {
          continue;
        }
        if (value.type !== "ready" || ready) continue;
        ready = true;
        clearTimeout(bootTimer);
        origin = value.origin;
        window = new BrowserWindow({
          width: 1380,
          height: 920,
          minWidth: 900,
          minHeight: 650,
          title: "botdone",
          backgroundColor: "#f8faf8",
          show: false,
          webPreferences: {
            nodeIntegration: false,
            contextIsolation: true,
            sandbox: true,
          },
        });
        window.on("page-title-updated", (e) => {
          e.preventDefault();
          window.setTitle("botdone");
        });
        window.on("close", (e) => {
          if (!quitting) {
            e.preventDefault();
            window.hide();
          }
        });
        window.webContents.setWindowOpenHandler(({ url }) => {
          if (url.startsWith("https://")) void shell.openExternal(url);
          return { action: "deny" };
        });
        window.webContents.on("will-navigate", (event, url) => {
          if (new URL(url).origin !== origin) event.preventDefault();
        });
        window.once("ready-to-show", show);
        void window.loadURL(value.url).catch((e) => fail(e.message));
      }
    });
  });
}
