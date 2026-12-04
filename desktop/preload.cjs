const { contextBridge, ipcRenderer } = require("electron");
contextBridge.exposeInMainWorld("botdoneConnection", {
  configuration: () => ipcRenderer.invoke("server-config"),
  connect: (origin, token) =>
    ipcRenderer.invoke("server-connect", { origin, token }),
});
