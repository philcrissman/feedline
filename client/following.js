// Who you follow: [{ url, handle }], where handle is null for an ordinary feed.
//
// While you're signed in, the list lives on your server, so every device has the same
// one. Otherwise it stays in this browser.

import { api } from "./posting.js";

const KEY = "subscriptions";

const load = () => {
  try { return JSON.parse(localStorage.getItem(KEY)) ?? []; } catch { return []; }
};
const save = (value) => {
  try { localStorage.setItem(KEY, JSON.stringify(value)); return true; } catch { return false; }
};

let list = load();
let onServer = false;

export const following = () => list;

// Returns false if this browser won't remember it.
export async function follow({ url, handle }) {
  if (onServer) list = (await api("POST", "/following", { feeds: [{ url, handle }] })).following;
  else {
    list = [...list, { url, handle }];
    return save(list);
  }
  return true;
}

export async function unfollow(url) {
  if (onServer) list = (await api("DELETE", "/following", { url })).following;
  else save(list = list.filter((s) => s.url !== url));
}

// Call after signing in or out, and to pick up changes made on another device.
export async function syncFollowing(signedIn) {
  if (!signedIn) {
    if (onServer) list = load();
    onServer = false;
    return;
  }
  // Hand over anything followed here before signing in. Then forget it, or unfollowing
  // someone on another device would be undone by this one.
  const kept = load();
  list = (kept.length ? await api("POST", "/following", { feeds: kept }) : await api("GET", "/following")).following;
  onServer = true;
  try { localStorage.removeItem(KEY); } catch { /* nothing was saved, then */ }
}
