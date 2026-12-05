const { app, BrowserWindow, Menu, ipcMain, session } = require("electron");
const fs = require("node:fs/promises");
const path = require("node:path");
const { pathToFileURL } = require("node:url");
const { serverOrigin } = require("./connection.cjs");
app.setName("botdone");
app.setPath(
  "userData",
  process.env.BOTDONE_CLIENT_DATA ||
    path.join(app.getPath("appData"), "botdone"),
);
let window,
  setup,
  quitting = false,
  connecting = false;
const setupURL = pathToFileURL(path.join(__dirname, "connect.html")).href;
const configPath = () => path.join(app.getPath("userData"), "server.json");
const show = () => {
  const current = setup ?? window;
  if (current) {
    current.show();
    current.focus();
  }
};
async function configure() {
  if (setup) {
    show();
    return;
  }
  setup = new BrowserWindow({
    width: 560,
    height: 530,
    resizable: false,
    title: "连接 botdone Server",
    backgroundColor: "#fafafa",
    webPreferences: {
      preload: path.join(__dirname, "preload.cjs"),
      nodeIntegration: false,
      contextIsolation: true,
      sandbox: true,
    },
  });
  setup.webContents.setWindowOpenHandler(() => ({ action: "deny" }));
  setup.webContents.on("will-navigate", (event, url) => {
    if (url !== setupURL) event.preventDefault();
  });
  setup.on("closed", () => {
    setup = undefined;
  });
  await setup.loadFile(path.join(__dirname, "connect.html"));
}
async function connect(origin) {
  if (connecting) throw new Error("正在连接，请稍候。");
  connecting = true;
  try {
    const pending = new BrowserWindow({
      width: 1380,
      height: 920,
      minWidth: 900,
      minHeight: 650,
      title: "botdone",
      backgroundColor: "#fafafa",
      show: false,
      webPreferences: {
        partition: "persist:botdone-workspace",
        nodeIntegration: false,
        contextIsolation: true,
        sandbox: true,
      },
    });
    pending.webContents.setWindowOpenHandler(() => ({ action: "deny" }));
    const restrictNavigation = (event, url) => {
      if (new URL(url).origin !== origin) event.preventDefault();
    };
    pending.webContents.on("will-navigate", restrictNavigation);
    pending.webContents.on("will-redirect", restrictNavigation);
    try {
      const response = await pending.webContents.session.fetch(
        origin + "/api/state",
        { signal: AbortSignal.timeout(15000), redirect: "error" },
      );
      if (!response.ok || !(await response.json()).members)
        throw new Error("该地址没有提供可用的 BotDone API。");
      await pending.loadURL(origin + "/");
      await fs.mkdir(app.getPath("userData"), { recursive: true });
      await fs.writeFile(configPath(), JSON.stringify({ origin }), {
        mode: 0o600,
      });
    } catch (e) {
      pending.destroy();
      throw e;
    }
    window?.destroy();
    window = pending;
    window.on("close", (event) => {
      if (!quitting) {
        event.preventDefault();
        window.hide();
      }
    });
    window.on("page-title-updated", (event) => {
      event.preventDefault();
      window.setTitle("botdone");
    });
    setup?.destroy();
    setup = undefined;
    show();
  } finally {
    connecting = false;
  }
}
if (!app.requestSingleInstanceLock()) app.quit();
else {
  app.on("second-instance", show);
  app.on("activate", () => {
    if (!window && !setup) void configure();
    else show();
  });
  app.on("window-all-closed", () => {});
  app.on("before-quit", () => {
    quitting = true;
  });
  process.on("SIGTERM", () => app.quit());
  process.on("SIGINT", () => app.quit());
  app.whenReady().then(async () => {
    session
      .fromPartition("persist:botdone-workspace")
      .setPermissionRequestHandler((_contents, _permission, callback) =>
        callback(false),
      );
    Menu.setApplicationMenu(
      Menu.buildFromTemplate([
        {
          label: "botdone",
          submenu: [
            { role: "about" },
            { label: "显示 botdone", click: show },
            { label: "连接 Server…", click: () => void configure() },
            { type: "separator" },
            { role: "hide" },
            { role: "quit" },
          ],
        },
        { role: "editMenu" },
        { role: "viewMenu" },
        { role: "windowMenu" },
      ]),
    );
    const trusted = (event) =>
      setup &&
      event.sender === setup.webContents &&
      event.senderFrame === setup.webContents.mainFrame &&
      event.senderFrame.url === setupURL;
    ipcMain.handle("server-config", async (event) => {
      if (!trusted(event)) throw new Error("无效请求");
      try {
        return JSON.parse(await fs.readFile(configPath(), "utf8")).origin;
      } catch {
        return "";
      }
    });
    ipcMain.handle("server-connect", async (event, value) => {
      if (!trusted(event) || typeof value?.origin !== "string")
        throw new Error("无效请求");
      await connect(serverOrigin(value.origin.trim()));
    });
    await configure();
  });
}
