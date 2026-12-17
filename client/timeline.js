// A timeline made from RSS feeds. No server: the browser fetches every feed itself.
//
// Posts come from strangers, so nothing here ever uses innerHTML. Feed HTML is read
// with DOMParser, which doesn't run it, then rebuilt from text and http(s) links only.

import { edit, remove, reply, signedInAs, startPosting } from "./posting.js";

const ATOM = "http://www.w3.org/2005/Atom";
const THREADING = "http://purl.org/syndication/thread/1.0";
const LONG = 500;            // characters shown before "Show more"
const DEFAULT_TTL = 60;      // minutes between checks if a feed doesn't say
const MIN_TTL = 5;
const TIMEOUT = 15_000;

const $ = (id) => document.getElementById(id);

// ---- Saved in this browser ----

const load = (key, fallback) => {
  try { return JSON.parse(localStorage.getItem(key)) ?? fallback; } catch { return fallback; }
};
const save = (key, value) => {
  try { localStorage.setItem(key, JSON.stringify(value)); return true; } catch { return false; }
};

let subscriptions = load("subscriptions", []);   // [{ url, handle }], handle is null for plain feeds
const firstSeen = load("firstSeen", {});         // when future-dated posts first turned up
const feeds = new Map();                         // url -> { title, ttl, posts, checked, problem }
const parents = new Map();                       // post ID -> post, "loading" or "missing"
const expanded = new Set();
let confirming = null;                           // the post whose Delete button was just pressed
let own = null;                                  // your own feed, while you're signed in

// Your server always has your newest posts, even if the public copy is somewhere else.
const sources = () => (own && !subscriptions.some((s) => s.url === own.url) ? [...subscriptions, own] : subscriptions);

// ---- Reading feeds ----

async function get(url, cache = "default") {
  let response;
  try {
    response = await fetch(url, { cache, credentials: "omit", signal: AbortSignal.timeout(TIMEOUT) });
  } catch (error) {
    if (error.name === "TimeoutError") throw new Error("Took too long to answer.");
    // Browsers deliberately don't say which of these it was.
    throw new Error("Couldn't read it. The site may be down, or may not allow other sites to read it (no CORS header).");
  }
  if (!response.ok) throw new Error(`The site answered with an error (${response.status}).`);
  return { text: await response.text(), url: response.url };
}

function findFeedLink(html, base) {
  const page = new DOMParser().parseFromString(html, "text/html");
  const link = page.querySelector('link[rel~="alternate"][type="application/rss+xml"][href]');
  return link && safeUrl(link.getAttribute("href"), base);
}

// Turns what someone typed into a subscription.
async function resolve(input) {
  // This page may only fetch over HTTPS, except from your own machine.
  const typed = input.trim().replace(/^http:\/\/(?!localhost\b)/i, "https://");
  if (/^https?:\/\//i.test(typed)) {
    const page = await get(typed);
    if (parseXml(page.text)) return { url: typed, handle: null };
    const url = findFeedLink(page.text, page.url);
    if (!url) throw new Error("That page isn't a feed and doesn't link to one.");
    return { url, handle: null };
  }
  const handle = typed.toLowerCase().replace(/^@/, "").replace(/\/$/, "");
  if (!/^([a-z0-9-]+\.)+[a-z0-9-]+$/.test(handle)) throw new Error("Enter a domain like example.net, or a full feed URL.");
  const page = await get(`https://${handle}/`);
  const url = findFeedLink(page.text, page.url);
  if (!url) throw new Error(`${handle} doesn't link to a feed.`);
  return { url, handle };
}

function parseXml(text) {
  const doc = new DOMParser().parseFromString(text.trimStart(), "text/xml");
  return doc.querySelector("parsererror") ? null : doc.querySelector("rss > channel");
}

const childText = (element, name) =>
  [...element.children].find((c) => c.localName === name && !c.namespaceURI)?.textContent.trim() ?? "";

const tagDomain = (guid) => /^tag:([^,]+),/.exec(guid)?.[1].toLowerCase() ?? null;

function parseFeed(text, { url, handle }) {
  const channel = parseXml(text);
  if (!channel) throw new Error("That isn't a valid RSS feed.");
  const title = childText(channel, "title") || handle || new URL(url).host;
  const ttl = Math.max(MIN_TTL, Number(childText(channel, "ttl")) || DEFAULT_TTL);

  const posts = [];
  for (const item of channel.getElementsByTagName("item")) {
    const link = safeUrl(childText(item, "link"), url);
    const guid = childText(item, "guid") || link;
    if (!guid) continue;
    // Someone else's post in this person's feed: don't pass it off as theirs.
    const domain = tagDomain(guid);
    if (handle && domain && domain !== handle) continue;

    const date = new Date(childText(item, "pubDate"));
    if (isNaN(date)) continue;
    const updated = new Date(item.getElementsByTagNameNS(ATOM, "updated")[0]?.textContent);
    posts.push({
      // An ID can only be trusted to be unique when it matches the domain it came from.
      key: handle && domain ? guid : `${url} ${guid}`, updated: isNaN(updated) ? null : updated, guid, link, date, title: childText(item, "title"), author: title,
      handle: handle ?? new URL(url).host,
      body: readHtml(childText(item, "description"), url),
      replyTo: item.getElementsByTagNameNS(THREADING, "in-reply-to")[0]?.getAttribute("ref") || null,
    });
  }
  return { title, ttl, posts };
}

// A post from the future sorts by when it was first seen, so nobody can pin themselves to the top.
function sortTime(post, now = Date.now()) {
  if (post.date <= now && !firstSeen[post.key]) return +post.date;
  if (!firstSeen[post.key]) {
    firstSeen[post.key] = now;
    save("firstSeen", firstSeen);
  }
  return Math.min(+post.date, firstSeen[post.key]);
}

async function refreshFeed(subscription, cache) {
  const previous = feeds.get(subscription.url);
  try {
    const { text } = await get(subscription.url, cache);
    feeds.set(subscription.url, { ...parseFeed(text, subscription), checked: Date.now(), problem: null });
  } catch (error) {
    // Keep showing what we had.
    feeds.set(subscription.url, {
      title: subscription.handle ?? subscription.url, ttl: DEFAULT_TTL, posts: [],
      ...previous, checked: Date.now(), problem: error.message,
    });
  }
}

async function refresh({ all = false } = {}) {
  const due = sources().filter(({ url }) => {
    const feed = feeds.get(url);
    return all || !feed || Date.now() - feed.checked >= feed.ttl * 60_000;
  });
  if (!due.length) return;
  // "no-cache" still lets the server answer "not modified", so a manual refresh stays cheap.
  await Promise.all(due.map((s) => refreshFeed(s, all ? "no-cache" : "default")));
  render();
}

async function loadParent(guid) {
  parents.set(guid, "loading");
  render();
  try {
    const subscription = await resolve(tagDomain(guid));
    const { text } = await get(subscription.url);
    parents.set(guid, parseFeed(text, subscription).posts.find((p) => p.guid === guid) ?? "missing");
  } catch {
    parents.set(guid, "missing");
  }
  render();
}

// ---- Safe text ----

function safeUrl(href, base) {
  try {
    const url = new URL(href, base);
    return href && /^https?:$/.test(url.protocol) ? url.href : null;
  } catch { return null; }
}

const BLOCKS = new Set(["P", "DIV", "LI", "BLOCKQUOTE", "PRE", "H1", "H2", "H3", "H4", "H5", "H6", "TR", "FIGURE"]);
const SKIP = new Set(["SCRIPT", "STYLE", "TEMPLATE", "NOSCRIPT", "IFRAME", "OBJECT", "SVG", "MATH"]);

// HTML in, a flat list of { text, href } out.
function readHtml(html, base) {
  const parts = [];
  const push = (text, href) => {
    const last = parts.at(-1);
    if (last && last.href === href) last.text += text;
    else parts.push({ text, href });
  };
  const walk = (node, href) => {
    for (const child of node.childNodes) {
      if (child.nodeType === Node.TEXT_NODE) push(child.data.replace(/\s+/g, " "), href);
      if (child.nodeType !== Node.ELEMENT_NODE || SKIP.has(child.tagName.toUpperCase())) continue;
      if (child.tagName === "BR") push("\n", href);
      else if (child.tagName === "IMG") push(child.alt ? `[image: ${child.alt}]` : "[image]", href);
      else {
        walk(child, child.tagName === "A" ? safeUrl(child.getAttribute("href"), base) : href);
        if (BLOCKS.has(child.tagName)) push("\n", null);
      }
    }
  };
  walk(new DOMParser().parseFromString(html, "text/html").body, null);
  return parts.flatMap((part) => (part.href ? [part] : linkify(part.text)));
}

function linkify(text) {
  return text.split(/(https?:\/\/[^\s<>"]+[^\s<>"'.,;:!?)\]])/).filter(Boolean)
    .map((piece) => ({ text: piece, href: /^https?:\/\//.test(piece) ? safeUrl(piece) : null }));
}

// ---- Drawing ----

function el(tag, props = {}, ...children) {
  const node = Object.assign(document.createElement(tag), props);
  node.append(...children.filter((c) => c != null));
  return node;
}

const anchor = (text, href) => el("a", { href, rel: "noopener noreferrer nofollow", target: "_blank", textContent: text });

function drawBody(parts, limit = Infinity) {
  const body = el("p", { className: "body" });
  let room = limit;
  for (const { text, href } of parts) {
    if (room <= 0) break;
    const shown = text.length > room ? `${text.slice(0, room).trimEnd()}…` : text;
    body.append(href ? anchor(shown, href) : shown);
    room -= text.length;
  }
  body.lastChild?.nodeType === Node.TEXT_NODE && (body.lastChild.data = body.lastChild.data.trimEnd());
  return body;
}

const clock = new Intl.DateTimeFormat(undefined, { dateStyle: "medium", timeStyle: "short" });

function drawByline(post) {
  const when = new Date(sortTime(post));
  return el("div", { className: "by" },
    el("span", { className: "name", textContent: post.author }),
    post.author === post.handle ? null : el("span", { className: "handle", textContent: post.handle }),
    el("time", { dateTime: when.toISOString(), textContent: clock.format(when) + (post.updated ? ", edited" : ""),
      title: post.updated ? `Edited ${clock.format(post.updated)}` : "" }));
}

function drawParent(guid, known) {
  const parent = known.get(guid) ?? parents.get(guid);
  const domain = tagDomain(guid);
  if (parent?.body) return el("div", { className: "parent" }, drawByline(parent), drawBody(parent.body, 200));
  const box = el("div", { className: "parent" });
  if (parent === "loading") box.append(`Loading the post from ${domain}…`);
  else if (parent === "missing") box.append(`In reply to a post from ${domain} that couldn't be found.`);
  else if (domain) box.append(button(`Show the post from ${domain} this replies to`, () => loadParent(guid), "link"));
  else box.append("In reply to another post.");
  return box;
}

function button(text, action, className = "") {
  const node = el("button", { type: "button", textContent: text, className });
  node.addEventListener("click", () => action(node));
  return node;
}

async function copyId(guid, node) {
  try {
    await navigator.clipboard.writeText(guid);
    node.textContent = "ID copied";
  } catch {
    node.textContent = guid;   // at least it can be selected by hand
  }
}

function drawPost(post, known) {
  const length = post.body.reduce((sum, p) => sum + p.text.length, 0);
  const open = expanded.has(post.key);
  const article = el("article", {},
    drawByline(post),
    post.replyTo ? drawParent(post.replyTo, known) : null,
    post.title ? el("h2", {}, post.link ? anchor(post.title, post.link) : post.title) : null,
    drawBody(post.body, open ? Infinity : LONG));
  const actions = el("div", { className: "actions" });
  if (length > LONG) {
    actions.append(button(open ? "Show less" : "Show more", () => {
      open ? expanded.delete(post.key) : expanded.add(post.key);
      render();
    }, "link"));
  }
  const domain = tagDomain(post.guid);
  if (domain && signedInAs()) {
    const excerpt = post.body.map((p) => p.text).join("").slice(0, 80);
    actions.append(button("Reply", () => reply(post.guid, post.handle, excerpt), "link"));
  } else if (domain) {
    actions.append(button("Copy ID to reply", (node) => copyId(post.guid, node), "link"));
  }
  if (domain && domain === signedInAs() && post.key === post.guid) {
    actions.append(button("Edit", (node) => edit(post.guid, node), "link"));
    actions.append(confirming === post.key
      ? button("Delete for good", (node) => { confirming = null; remove(post.guid, node); }, "link danger")
      : button("Delete", () => { confirming = post.key; render(); }, "link"));
    if (confirming === post.key) actions.append(button("Keep it", () => { confirming = null; render(); }, "link"));
  }
  article.append(actions);
  return article;
}

function render() {
  const posts = [...new Map(sources().flatMap(({ url }) => feeds.get(url)?.posts ?? []).map((p) => [p.key, p])).values()]
    .map((post) => [sortTime(post), post]).sort((a, b) => b[0] - a[0]).map(([, post]) => post);
  const known = new Map(posts.filter((p) => tagDomain(p.guid)).map((p) => [p.guid, p]));

  $("timeline").replaceChildren(...(posts.length
    ? posts.map((post) => drawPost(post, known))
    : [el("p", { className: "empty", textContent: sources().length ? "No posts yet." : "Follow someone and their posts will show up here." })]));

  $("count").textContent = subscriptions.length;
  $("subscriptions").replaceChildren(...subscriptions.map((s) => {
    const feed = feeds.get(s.url);
    return el("li", {},
      el("div", {}, s.handle ?? s.url, feed?.problem ? el("span", { className: "problem", textContent: feed.problem }) : null),
      button("Unfollow", () => unfollow(s.url)));
  }));
}

// ---- Following ----

function say(message, bad = false) {
  $("status").textContent = message;
  $("status").classList.toggle("bad", bad);
}

function unfollow(url) {
  subscriptions = subscriptions.filter((s) => s.url !== url);
  feeds.delete(url);
  save("subscriptions", subscriptions);
  render();
}

$("follow").addEventListener("submit", async (event) => {
  event.preventDefault();
  const input = $("address");
  say("Looking for the feed…");
  try {
    const subscription = await resolve(input.value);
    if (subscriptions.some((s) => s.url === subscription.url)) return say("You already follow that feed.");
    const { text } = await get(subscription.url);
    feeds.set(subscription.url, { ...parseFeed(text, subscription), checked: Date.now(), problem: null });
    subscriptions.push(subscription);
    const saved = save("subscriptions", subscriptions);
    input.value = "";
    say(`Following ${subscription.handle ?? subscription.url}.${saved ? "" : " This browser won't remember it after you close the page."}`);
    render();
  } catch (error) {
    say(error.message, true);
  }
});

$("refresh").addEventListener("click", async () => {
  $("refresh").disabled = true;
  await refresh({ all: true });
  $("refresh").disabled = false;
});

// After signing in or out, or changing a post: show your own feed as it is now.
async function catchUp() {
  const handle = signedInAs();
  own = handle ? { url: new URL("/social.xml", location.href).href, handle } : null;
  if (own) await refreshFeed(own, "no-cache");
  render();
}

$("following").open = !subscriptions.length;
render();
startPosting(catchUp).then((found) => found && catchUp());
refresh();
setInterval(() => { if (!document.hidden) refresh(); }, 60_000);
document.addEventListener("visibilitychange", () => { if (!document.hidden) refresh(); });
