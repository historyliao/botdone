const packaging = import("@electron/packager");
const path = require("node:path");
const root = path.resolve(__dirname, "..");
packaging
  .then(({ packager }) =>
    packager({
      dir: __dirname,
      electronZipDir: process.env.ELECTRON_ZIP_DIR,
      name: "botdone",
      platform: "darwin",
      arch: process.arch,
      appBundleId: "dev.local.remote-codex",
      appVersion: "0.7.0",
      buildVersion: "7",
      out: path.join(root, ".build", "desktop"),
      overwrite: true,
      asar: true,
      ignore: [/package\.cjs$/, /\.test\.cjs$/],
    }),
  )
  .then((paths) => console.log(paths.join("\n")))
  .catch((e) => {
    console.error(e);
    process.exit(1);
  });
