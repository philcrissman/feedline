// A timeline made from RSS feeds. No server: the browser fetches every feed itself.
//
// Posts come from strangers, so nothing here ever uses innerHTML. Feed HTML is read
// with DOMParser, which doesn't run it, then rebuilt from text and http(s) links only.

import { follow, following, syncFollowing, unfollow } from "./following.js";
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

const firstSeen = load("firstSeen", {});         // when future-dated posts first turned up
const feeds = new Map();                         // url -> { title, ttl, posts, checked, problem }
const parents = new Map();                       // post ID -> post, "loading" or "missing"
const expanded = new Set();
let confirming = null;                           // the post whose Delete button was just pressed
let own = null;                                  // your own feed, while you're signed in
let visiting = null;                             // { address, subscription, feed, problem }, on a person's page

// Your server always has your newest posts, even if the public copy is somewhere else.
const sources = () => (own && !following().some((s) => s.url === own.url) ? [...following(), own] : following());

// A person's address in this client: their domain, or the URL of an ordinary feed.
const addressOf = ({ handle, url }) => handle ?? url;
const pageOf = (address) => `#${address.replace(/[%\s]/g, encodeURIComponent)}`;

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
      handle: handle ?? new URL(url).host, address: handle ?? url,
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

// Web addresses, and @-mentions of a domain. A mention only links to a page in this
// client, so nothing is fetched from that domain until someone clicks it.
const LABEL = "[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?";
const LINKS = new RegExp(`(https?:\\/\\/[^\\s<>"]+[^\\s<>"'.,;:!?)\\]])|(?<![\\w@./-])@((?:${LABEL}\\.)+[a-z][a-z0-9-]{0,61}[a-z0-9])(?![\\w@-])`, "gi");

function linkify(text) {
  const parts = [];
  let end = 0;
  for (const match of text.matchAll(LINKS)) {
    const [found, url, domain] = match;
    if (match.index > end) parts.push({ text: text.slice(end, match.index), href: null });
    parts.push({ text: found, href: url ? safeUrl(url) : pageOf(domain.toLowerCase()) });
    end = match.index + found.length;
  }
  if (end < text.length) parts.push({ text: text.slice(end), href: null });
  return parts;
}

// ---- Drawing ----

function el(tag, props = {}, ...children) {
  const node = Object.assign(document.createElement(tag), props);
  node.append(...children.filter((c) => c != null));
  return node;
}

const anchor = (text, href) => (href.startsWith("#") ? el("a", { href, textContent: text }) : el("a", { href, rel: "noopener noreferrer nofollow", target: "_blank", textContent: text }));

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
    el("span", { className: "name" }, anchor(post.author, pageOf(post.address))),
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
  else if (parent === "missing") box.append("In reply to a post from ", anchor(domain, pageOf(domain)), " that couldn't be found.");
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
  const all = [...new Map(sources().flatMap(({ url }) => feeds.get(url)?.posts ?? []).map((p) => [p.key, p])).values()];
  const shown = visiting ? visiting.feed?.posts ?? [] : all;
  const posts = shown.map((post) => [sortTime(post), post]).sort((a, b) => b[0] - a[0]).map(([, post]) => post);
  const known = new Map([...all, ...posts].filter((p) => p.key === p.guid).map((p) => [p.guid, p]));

  const nothing = visiting ? (visiting.feed ? "No posts yet." : "")
    : sources().length ? "No posts yet." : "Follow someone and their posts will show up here.";
  $("timeline").replaceChildren(...(posts.length
    ? posts.map((post) => drawPost(post, known))
    : nothing ? [el("p", { className: "empty", textContent: nothing })] : []));

  $("following").hidden = !!visiting;
  $("person").hidden = !visiting;
  document.body.classList.toggle("visiting", !!visiting);
  if (visiting) drawPerson();
  $("count").textContent = following().length;
  $("subscriptions").replaceChildren(...following().map((s) => {
    const feed = feeds.get(s.url);
    return el("li", {},
      el("div", {}, anchor(addressOf(s), pageOf(addressOf(s))), feed?.problem ? el("span", { className: "problem", textContent: feed.problem }) : null),
      button("Unfollow", (node) => change(node, "status", async () => {
        await unfollow(s.url);
        return `Unfollowed ${addressOf(s)}.`;
      })));
  }));
}

// ---- A person's page ----

const isFollowed = (url) => following().some((s) => s.url === url);

function drawPerson() {
  const { address, subscription, feed, problem } = visiting;
  $("person-name").textContent = feed?.title ?? address;
  $("person-address").textContent = feed && feed.title !== address ? address : "";
  document.title = `${feed?.title ?? address} · Timeline`;
  const button = $("person-follow");
  const you = subscription?.handle && subscription.handle === signedInAs();
  button.hidden = !feed || you;
  if (feed) button.textContent = isFollowed(subscription.url) ? "Unfollow" : "Follow";
  if (you) say("This is you.", false, "person-status");
  else if (problem) say(problem, true, "person-status");
}

// Shows whoever the address bar names, or the timeline if it names nobody.
async function route() {
  let address = location.hash.slice(1);
  try { address = decodeURIComponent(address); } catch { /* use it as it is */ }
  confirming = null;
  if (!address) {
    const back = visiting;
    visiting = null;
    document.title = "Timeline";
    render();
    if (back) scrollTo(0, 0);
    return;
  }

  const here = visiting = { address };
  const known = [own, ...sources()].find((s) => s && addressOf(s) === address);
  if (known) Object.assign(here, { subscription: known, feed: feeds.get(known.url) });
  say(here.feed ? "" : "Looking for the feed…", false, "person-status");
  render();
  scrollTo(0, 0);
  $("person-name").focus({ preventScroll: true });
  try {
    const subscription = known ?? await resolve(address);
    const { text } = await get(subscription.url);
    Object.assign(here, { subscription, feed: { ...parseFeed(text, subscription), checked: Date.now(), problem: null } });
    if (visiting === here) say("", false, "person-status");
  } catch (error) {
    here.problem = error.message;
  }
  // They may have clicked on someone else while this one was loading.
  if (visiting === here) render();
}

$("person-follow").addEventListener("click", () => change($("person-follow"), "person-status", async () => {
  const { subscription, feed, address } = visiting;
  if (isFollowed(subscription.url)) {
    await unfollow(subscription.url);
    return `Unfollowed ${address}.`;
  }
  feeds.set(subscription.url, feed);
  return followed(subscription, await follow(subscription));
}));

// ---- Following ----

function say(message, bad = false, where = "status") {
  $(where).textContent = message;
  $(where).classList.toggle("bad", bad);
}

const followed = (subscription, saved) =>
  `Following ${addressOf(subscription)}.${saved ? "" : " This browser won't remember it after you close the page."}`;

// Runs a change with its button disabled, then says how it went.
async function change(node, where, action) {
  node.disabled = true;
  try {
    const message = await action();
    render();
    say(message, false, where);
  } catch (error) {
    say(error.message, true, where);
  } finally {
    node.disabled = false;
  }
}

$("follow").addEventListener("submit", (event) => {
  event.preventDefault();
  say("Looking for the feed…");
  change($("follow").querySelector("button"), "status", async () => {
    const subscription = await resolve($("address").value);
    if (isFollowed(subscription.url)) return "You already follow that feed.";
    const { text } = await get(subscription.url);
    feeds.set(subscription.url, { ...parseFeed(text, subscription), checked: Date.now(), problem: null });
    const saved = await follow(subscription);
    $("address").value = "";
    return followed(subscription, saved);
  });
});

$("refresh").addEventListener("click", async () => {
  $("refresh").disabled = true;
  await sync();
  await refresh({ all: true });
  if (visiting) await route();
  $("refresh").disabled = false;
});

// Who you follow may have changed on another device.
async function sync() {
  try {
    await syncFollowing(!!signedInAs());
  } catch (error) {
    say(`Couldn't get the list of who you follow. ${error.message}`, true);
  }
}

// After signing in or out, or changing a post: show your own feed as it is now.
async function catchUp() {
  const handle = signedInAs();
  own = handle ? { url: new URL("/social.xml", location.href).href, handle } : null;
  await sync();
  if (own) await refreshFeed(own, "no-cache");
  if (visiting && addressOf(visiting.subscription ?? {}) === handle && own) visiting.feed = feeds.get(own.url);
  render();
  refresh();   // not waited for, because one slow feed shouldn't hold everything up
}

addEventListener("hashchange", () => {
  // Old news by now, unless it's offering to publish again.
  if (!$("posting-status").querySelector("button")) $("posting-status").textContent = "";
  route();
});
$("following").open = !following().length;
startPosting(catchUp).then((found) => found && catchUp()).then(route);
refresh();
setInterval(() => { if (!document.hidden) refresh(); }, 60_000);
document.addEventListener("visibilitychange", () => { if (!document.hidden) refresh(); });
