#!/usr/bin/env node
// Drives the vendored gemini-app2api gateway for the maki plugin: starts the
// server, signs in with a callback URL read from a file, mints the API key
// and clears the sign-in. The stock CLI is not used because it hardcodes
// /usr/bin/flock and reads the sign-in callback from a terminal.
import fs from "node:fs";
import { PassThrough } from "node:stream";

const [, , command, ...args] = process.argv;
const root = new URL("../vendor/", import.meta.url);
const load = (file) => import(new URL(file, root));
// The gateway locks its state with flock on a fixed fd; resolve it from PATH.
const flockHelper = process.platform === "linux" ? { command: "flock", args: ["-n", "-E", "75", "3"] } : null;

async function openStore() {
  const { StateStore } = await load("src/gateway/state.mjs");
  const store = new StateStore({ flockHelper });
  store.lock();
  store.reload();
  return store;
}

async function start() {
  const { validateSettings } = await load("src/gateway/state.mjs");
  const { createGateway } = await load("src/gateway/app.mjs");
  const { Accounts } = await load("src/gateway/accounts.mjs");
  const store = await openStore();
  try {
    const settings = store.settings();
    validateSettings(settings);
    store.ensureInitialized();
    const callbackPort = Number(process.env.GATEWAY_CALLBACK_PORT ?? 18765);
    const callbackHost = process.env.GATEWAY_CALLBACK_HOST ?? "127.0.0.1";
    const app = createGateway({ store, callbackPort, callbackHost });
    const origin = await app.listen(settings);
    console.log(JSON.stringify({ event: "gateway.started", origin }));
    // The gateway refreshes an account's quota only when its console asks,
    // so keep the state file current for maki's usage display.
    const accounts = new Accounts(store, { callbackPort, callbackHost });
    const refreshQuota = () => {
      for (const account of store.data.accounts) accounts.refreshQuota(account.id).catch(() => {});
    };
    const quotaTimer = setInterval(refreshQuota, 10 * 60 * 1000);
    quotaTimer.unref();
    refreshQuota();
    const stop = async () => {
      clearInterval(quotaTimer);
      try {
        await app.close();
      } finally {
        store.unlock();
      }
      process.exit(0);
    };
    for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) process.on(signal, stop);
  } catch (error) {
    store.unlock();
    throw error;
  }
}

async function login(callbackFile) {
  const { runCliLogin } = await load("src/gateway/cli-login.mjs");
  const input = new PassThrough();
  // maki cannot write to a job's stdin, so the pasted URL arrives through a file.
  const poll = setInterval(() => {
    let url;
    try {
      url = fs.readFileSync(callbackFile, "utf8").trim();
    } catch {
      return;
    }
    fs.rmSync(callbackFile, { force: true });
    if (url) input.write(url + "\n");
  }, 250);
  try {
    const result = await runCliLogin(["--accept-terms"], {
      input,
      output: process.stdout,
      storeOptions: { flockHelper },
    });
    const store = new StateStore({ createIfMissing: false, flockHelper });
    store.reload();
    console.log(
      JSON.stringify({
        event: "login.done",
        ...result,
        accounts: store.data.accounts.map((account) => ({ id: account.id, label: account.label })),
      }),
    );
  } finally {
    clearInterval(poll);
  }
  process.exit(0);
}

async function removeAccounts() {
  const { Accounts } = await load("src/gateway/accounts.mjs");
  const store = await openStore();
  try {
    const accounts = new Accounts(store);
    for (const account of [...store.data.accounts]) accounts.remove(account.id);
  } finally {
    store.unlock();
  }
}

try {
  if (Number(process.versions.node.split(".")[0]) < 22) throw new Error("Node 22 or newer is required");
  if (!process.env.GATEWAY_DATA_DIR) throw new Error("GATEWAY_DATA_DIR is not set");
  fs.mkdirSync(process.env.GATEWAY_DATA_DIR, { recursive: true, mode: 0o700 });
  if (command === "start") await start();
  else if (command === "login") await login(args[0]);
  else if (command === "key") {
    const store = await openStore();
    try {
      // One key serves maki. Replace the one an unfinished sign-in left behind.
      store.data.keys = store.data.keys.filter((key) => key.label !== "maki");
      console.log(JSON.stringify(store.createKey("maki")));
    } finally {
      store.unlock();
    }
  }
  else if (command === "logout") await removeAccounts();
  else throw new Error("unknown command: " + command);
} catch (error) {
  console.error(JSON.stringify({ event: "maki.error", code: error.code ?? error.message }));
  process.exit(1);
}
