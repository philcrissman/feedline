// Posting to your own feed. Only does anything when server.rb is serving the page:
// on a static host there's nobody to ask, so the timeline stays read-only.

const $ = (id) => document.getElementById(id);

let session = { signed_in: false };
let target = null;              // { kind: "reply" | "edit", id }, or null for a new post
let changed = () => {};         // called when the timeline should catch up

export const signedInAs = () => (session.signed_in ? session.handle : null);
export const ownFeed = () => (session.signed_in ? new URL(session.feed, location.href).href : null);

class Refused extends Error {
  constructor(status, data) {
    super(data.error ?? "The server couldn't do that.");
    this.status = status;
    this.verify = data.verify;
  }
}

export async function api(method, path, body) {
  let response;
  try {
    response = await fetch(path, {
      method,
      headers: method === "GET" ? {} : { "Content-Type": "application/json" },
      body: method === "GET" ? undefined : JSON.stringify(body ?? {}),
    });
  } catch {
    throw new Error("Couldn't reach your server. Nothing was lost, so you can try again.");
  }
  const data = await response.json().catch(() => ({}));
  if (!response.ok) throw new Refused(response.status, data);
  return data;
}

// Asks your server to read a page that this browser isn't allowed to. A few at a time,
// because the server has limits of its own.
const LINE = 6;
let reading = 0;
const queue = [];

export async function fetchForMe(url, fresh) {
  if (reading >= LINE) await new Promise((go) => queue.push(go));
  else reading += 1;
  try {
    return await api("GET", `/fetch?${new URLSearchParams({ url, ...(fresh && { fresh: 1 }) })}`);
  } finally {
    if (queue.length) queue.shift()();
    else reading -= 1;
  }
}

// ---- Passkeys ----
// Browsers want bytes where JSON has base64url text. Newer ones convert by themselves,
// but not all of them do yet.

const toBytes = (text) => Uint8Array.from(atob(text.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));
const toText = (buffer) => btoa(String.fromCharCode(...new Uint8Array(buffer)))
  .replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");

function describe(credential, fields) {
  const response = Object.fromEntries(fields.filter((f) => credential.response[f]).map((f) => [f, toText(credential.response[f])]));
  return { type: credential.type, id: credential.id, rawId: toText(credential.rawId), response };
}

async function askBrowser(action) {
  if (!window.PublicKeyCredential) throw new Error("This browser doesn't support passkeys.");
  try {
    return await action();
  } catch (error) {
    if (error.name === "InvalidStateError") throw new Error("This device already has a passkey for your feed.");
    throw new Error("The passkey wasn't used. You can try again.");
  }
}

async function usePasskey() {
  const options = await api("POST", "/session/options");
  const publicKey = { ...options, challenge: toBytes(options.challenge), allowCredentials: [] };
  const credential = await askBrowser(() => navigator.credentials.get({ publicKey }));
  session = await api("POST", "/session", {
    credential: describe(credential, ["clientDataJSON", "authenticatorData", "signature", "userHandle"]),
  });
}

async function createPasskey(code) {
  const options = await api("POST", "/passkeys/options", { code });
  const publicKey = {
    ...options,
    challenge: toBytes(options.challenge),
    user: { ...options.user, id: toBytes(options.user.id) },
    excludeCredentials: (options.excludeCredentials ?? []).map((c) => ({ ...c, id: toBytes(c.id) })),
  };
  const credential = await askBrowser(() => navigator.credentials.create({ publicKey }));
  session = await api("POST", "/passkeys", { code, credential: describe(credential, ["clientDataJSON", "attestationObject"]) });
}

// Some actions need a passkey that was used recently. Ask for it only when that's so.
async function withPasskey(action) {
  try {
    return await action();
  } catch (error) {
    if (!error.verify) throw error;
    await usePasskey();
    return action();
  }
}

// ---- The page ----

function say(message, { bad = false, retry = false } = {}) {
  $("posting-status").replaceChildren(message);
  $("posting-status").classList.toggle("bad", bad);
  if (!retry) return;
  const again = Object.assign(document.createElement("button"), { type: "button", className: "link", textContent: "Publish again" });
  again.addEventListener("click", () => attempt(again, async () => report(await api("POST", "/publish"), "Published.")));
  $("posting-status").append(" ", again);
}

function report(result, message) {
  if (result.published) say(message);
  else say("Saved on your server, but it couldn't be published. Don't post it again.", { bad: true, retry: true });
}

// Runs something with its button disabled, and shows what went wrong if it fails.
async function attempt(button, action) {
  button.disabled = true;
  try {
    await action();
  } catch (error) {
    if (error.status === 401) session = { ...session, signed_in: false };
    say(error.message, { bad: true });
    draw();
  } finally {
    button.disabled = false;
  }
}

function draw() {
  const on = session.signed_in;
  $("sign-in").hidden = on || session.needs_setup || !session.feed_server;
  $("setup").hidden = on || !session.needs_setup;
  // Keep a half-written post on screen if the session ends, so it isn't lost.
  $("composer").hidden = !on && !$("text").value;
  $("composer").classList.toggle("aimed", !!target);
  $("send").disabled = !on;
  $("account").hidden = !on;
  $("who").textContent = on ? `You're posting as ${session.handle}.` : "";
  $("context").hidden = !target;
  $("cancel").hidden = !target;
  $("send").textContent = target?.kind === "edit" ? "Save" : target ? "Reply" : "Post";
  document.querySelector("label[for=text]").textContent = target?.kind === "edit" ? "Edit your post" : target ? "Your reply" : "New post";
}

function aim(next, context = "", text) {
  target = next;
  $("context").textContent = context;
  if (text !== undefined) $("text").value = text;
  draw();
  if (next) {
    $("composer").scrollIntoView({ block: "nearest" });
    $("text").focus();
  }
}

async function signedIn(message) {
  session = { ...session, feed_server: true, needs_setup: false };
  say(message);
  draw();
  await changed();
}

export function reply(id, author, excerpt) {
  say("");
  aim({ kind: "reply", id }, `Replying to ${author}: ${excerpt}`, target?.kind === "edit" ? "" : undefined);
}

export function edit(id, button) {
  if ($("text").value.trim() && target?.id !== id) return say("Finish or clear what you're writing first.", { bad: true });
  return attempt(button, async () => {
    const { text } = await api("GET", `/posts/${encodeURIComponent(id)}`);
    say("");
    aim({ kind: "edit", id }, "", text);
  });
}

export function remove(id, button) {
  return attempt(button, async () => {
    report(await withPasskey(() => api("DELETE", `/posts/${encodeURIComponent(id)}`)), "Deleted.");
    if (target?.id === id) aim(null, "", target.kind === "edit" ? "" : undefined);
    await changed();
  });
}

// Looks for a server. Returns false on a static host, and the page stays read-only.
export async function startPosting(onChange) {
  changed = onChange;
  try {
    const found = await api("GET", "/session");
    if (!found.feed_server) return false;
    session = found;
  } catch { return false; }

  $("sign-in").addEventListener("click", () => attempt($("sign-in"), async () => {
    await usePasskey();
    await signedIn("Signed in.");
  }));

  $("setup").addEventListener("submit", (event) => {
    event.preventDefault();
    attempt(event.submitter ?? $("setup").querySelector("button"), async () => {
      await createPasskey($("code").value);
      $("code").value = "";
      await signedIn("You're all set. Write your first post.");
    });
  });

  $("add-passkey").addEventListener("click", () => attempt($("add-passkey"), async () => {
    await withPasskey(() => createPasskey());
    await signedIn("Passkey added.");
  }));

  $("sign-out").addEventListener("click", () => attempt($("sign-out"), async () => {
    await api("DELETE", "/session");
    session = { ...session, signed_in: false };
    aim(null, "", "");
    say("Signed out.");
    await changed();
  }));

  $("cancel").addEventListener("click", () => {
    say("");
    aim(null, "", target?.kind === "edit" ? "" : undefined);
  });

  $("composer").addEventListener("submit", (event) => {
    event.preventDefault();
    attempt($("send"), async () => {
      const text = $("text").value;
      const result = target?.kind === "edit"
        ? await withPasskey(() => api("PATCH", `/posts/${encodeURIComponent(target.id)}`, { text }))
        : await api("POST", "/posts", { text, reply_to: target?.id });
      report(result, target?.kind === "edit" ? "Saved." : "Posted.");
      aim(null, "", "");
      await changed();
    });
  });

  // Control or Command plus Enter sends, as in most chat and mail apps.
  $("text").addEventListener("keydown", (event) => {
    if (event.key === "Enter" && (event.ctrlKey || event.metaKey)) $("composer").requestSubmit($("send"));
  });

  draw();
  return true;
}
