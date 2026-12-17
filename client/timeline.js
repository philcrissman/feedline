// A timeline made from RSS feeds. No server: the browser fetches every feed itself.
//
// Posts come from strangers, so nothing here ever uses innerHTML. Feed HTML is read
// with DOMParser, which doesn't run it, then rebuilt from text and http(s) links only.

import { follow, following, syncFollowing, unfollow } from "./following.js";
import { edit, fetchForMe, ownFeed, remove, reply, signedInAs, startPosting } from "./posting.js";

const ATOM = "http://www.w3.org/2005/Atom";
const CONTENT = "http://purl.org/rss/1.0/modules/content/";
const DUBLIN = "http://purl.org/dc/elements/1.1/";
const THREADING = "http://purl.org/syndication/thread/1.0";
const LONG = 500;            // characters shown before "Show more"
const DEFAULT_TTL = 60;      // minutes between checks if a feed doesn't say
const MIN_TTL = 5;
const TIMEOUT = 15_000;
const AT_ONCE = 20;          // feeds being fetched at the same time
const PAGE = 100;            // posts added by "Show older posts"
const REDRAW = 300;          // milliseconds between redraws while feeds are arriving
const ARCHIVES = 24;         // files to open in search of older posts, before asking again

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
const fetching = new Map();                      // url -> the fetch that's already under way
let waiting = 0;                                 // feeds still to arrive
let shown = new Set();                           // posts on the page now. See `choose`.
let confirming = null;                           // the post whose Delete button was just pressed
let own = null;                                  // your own feed, while you're signed in
let visiting = null;                             // { address, subscription, feed, problem }, on a person's page

// Your server always has your newest posts, even if the public copy is somewhere else.
const sources = () => (own && !following().some((s) => s.url === own.url) ? [...following(), own] : following());

// A person's address in this client: their domain, or the URL of an ordinary feed.
const addressOf = ({ handle, url }) => handle ?? url;
const pageOf = (address) => `#${address.replace(/[%\s]/g, encodeURIComponent)}`;

// ---- Reading feeds ----

// Sites that only your server can read. Remembered, so each isn't tried twice every time.
const closed = new Set(load("closed", []));

async function get(url, cache = "default") {
  const { origin } = new URL(url);
  const throughServer = () => fetchForMe(url, cache === "no-cache");
  if (closed.has(origin) && signedInAs()) return throughServer();
  try {
    const response = await fetch(url, { cache, credentials: "omit", signal: AbortSignal.timeout(TIMEOUT) });
    const text = await response.text();
    if (response.ok) return { text, url: response.url };
    throw Object.assign(new Error(`The site answered with an error (${response.status}).`), { name: "SiteError" });
  } catch (error) {
    if (error.name === "SiteError") throw error;
    if (error.name === "TimeoutError") throw new Error("Took too long to answer.");
    // The site may be down, or may not let other sites read it, as most ordinary feeds
    // don't. Browsers deliberately don't say which.
    if (signedInAs()) {
      const page = await throughServer();
      closed.add(origin);
      save("closed", [...closed]);
      return page;
    }
    throw new Error("Couldn't read it. The site may be down, or may not let a web page read it. If you run your own server, sign in and it can read it for you.");
  }
}

function findFeedLink(html, base) {
  const page = new DOMParser().parseFromString(html, "text/html");
  const link = page.querySelector('link[rel~="alternate"][type="application/rss+xml"][href]')
    ?? page.querySelector('link[rel~="alternate"][type="application/atom+xml"][href]');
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

// The part of an RSS or Atom document that holds its posts, or null if it's neither.
function parseXml(text) {
  const doc = new DOMParser().parseFromString(text.trimStart(), "text/xml");
  if (doc.querySelector("parsererror")) return null;
  const root = doc.documentElement;
  return root.localName === "feed" && root.namespaceURI === ATOM ? root : doc.querySelector("rss > channel");
}

const childOf = (element, name, space = null) =>
  [...element.children].find((c) => c.localName === name && c.namespaceURI === space);
const childText = (element, name, space) => childOf(element, name, space)?.textContent.trim() ?? "";

// The domain in a post ID, if it's the kind of ID that social feeds use. Other feeds have
// tag IDs too, which often name the software's domain and not the author's.
const tagDomain = (guid) => /^tag:([^,]+),\d{4}-\d{2}-\d{2}:\d{6}Z$/.exec(guid)?.[1].toLowerCase() ?? null;

const escapeText = (text) => text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/\n/g, "<br>");

function readRssItem(item, base) {
  const link = safeUrl(childText(item, "link"), base);
  return {
    guid: childText(item, "guid") || link, link,
    date: childText(item, "pubDate") || childText(item, "date", DUBLIN),
    updated: childText(item, "updated", ATOM),
    title: decode(childText(item, "title")),
    html: childText(item, "description") || childText(item, "encoded", CONTENT),
    replyTo: childOf(item, "in-reply-to", THREADING)?.getAttribute("ref") || null,
  };
}

function readAtomEntry(entry, base) {
  const link = [...entry.children].find((c) => c.localName === "link" && (c.getAttribute("rel") ?? "alternate") === "alternate");
  const text = (element) => {
    const type = element?.getAttribute("type") ?? "text";
    if (!element) return "";
    if (type === "xhtml") return new XMLSerializer().serializeToString(element);
    return type.includes("html") ? element.textContent : escapeText(element.textContent);
  };
  const title = childOf(entry, "title", ATOM);
  return {
    guid: childText(entry, "id", ATOM), link: safeUrl(link?.getAttribute("href"), base),
    date: childText(entry, "published", ATOM) || childText(entry, "updated", ATOM),
    updated: "",   // nearly every Atom entry has this, so it doesn't mean "edited"
    title: plain(readHtml(text(title), base)),
    html: text(childOf(entry, "summary", ATOM) ?? childOf(entry, "content", ATOM)),
    replyTo: null,
  };
}

const plain = (parts) => parts.map((p) => p.text).join("").trim();

// RSS titles are meant to be plain text, but many blogs encode them twice.
const decode = (title) => (/&(#\w+|[a-z]\w*);/i.test(title) ? plain(readHtml(title)) : title);

function parseFeed(text, { url, handle }) {
  const channel = parseXml(text);
  if (!channel) throw new Error("That isn't a feed this can read.");
  const atom = channel.namespaceURI === ATOM;
  const title = decode(childText(channel, "title", atom ? ATOM : null)) || handle || new URL(url).host;
  const ttl = Math.max(MIN_TTL, Number(childText(channel, "ttl")) || DEFAULT_TTL);

  const posts = [];
  for (const item of channel.children) {
    if (item.localName !== (atom ? "entry" : "item")) continue;
    const post = atom ? readAtomEntry(item, url) : readRssItem(item, url);
    const date = new Date(post.date);
    if (!post.guid || isNaN(date)) continue;
    // Someone else's post in this person's feed: don't pass it off as theirs.
    const domain = tagDomain(post.guid);
    if (handle && domain && domain !== handle) continue;

    const updated = new Date(post.updated);
    posts.push({
      ...post, date, author: title, updated: isNaN(updated) ? null : updated,
      // An ID can only be trusted to be unique when it matches the domain it came from.
      key: handle && domain ? post.guid : `${url} ${post.guid}`,
      handle: handle ?? new URL(url).host, address: handle ?? url, base: url,
    });
  }
  // Links to files with older posts. The main file is kept short. (RFC 5005)
  const linked = (rel) => [...channel.children].find((c) => c.namespaceURI === ATOM && c.localName === "link" && c.getAttribute("rel") === rel);
  return { title, ttl, posts, older: safeUrl(linked("prev-archive")?.getAttribute("href"), url), archives: safeUrl(linked("archives")?.getAttribute("href"), url) };
}

// Finds which archive an older post is in. The list says when each one starts, and a
// post's ID says when it was posted. Each archive runs until the next one starts.
async function archiveFor(guid, listUrl) {
  const [, date, h, m, s] = /^tag:[^,]+,(\d{4}-\d{2}-\d{2}):(\d{2})(\d{2})(\d{2})Z$/.exec(guid) ?? [];
  const posted = Date.parse(`${date}T${h}:${m}:${s}Z`);
  if (!posted) return null;
  const list = new DOMParser().parseFromString((await get(listUrl)).text, "text/xml");
  const archives = [...list.querySelectorAll("outline[xmlUrl][created]")]
    .map((o) => ({ start: Date.parse(o.getAttribute("created")), url: safeUrl(o.getAttribute("xmlUrl"), listUrl) }))
    .filter((a) => a.start && a.url)
    .sort((a, b) => a.start - b.start);
  return (archives.findLast((a) => a.start <= posted) ?? archives[0])?.url ?? null;
}

// A post's text, worked out the first time it's needed. Most posts are never drawn.
const bodyOf = (post) => (post.body ??= readHtml(post.html, post.base));

// A post from the future sorts by when it was first seen, so nobody can pin themselves to the top.
function sortTime(post) {
  if (post.time) return post.time;
  const now = Date.now();
  if (post.date > now && !firstSeen[post.key]) {
    firstSeen[post.key] = now;
    save("firstSeen", firstSeen);
  }
  return (post.time = Math.min(+post.date, firstSeen[post.key] ?? Infinity));
}

function refreshFeed(subscription, cache) {
  const { url } = subscription;
  const fetched = fetching.get(url) ?? (async () => {
    const previous = feeds.get(url);
    try {
      const { text } = await get(url, cache);
      feeds.set(url, { ...parseFeed(text, subscription), checked: Date.now(), problem: null });
    } catch (error) {
      // Keep showing what we had.
      feeds.set(url, {
        title: addressOf(subscription), ttl: DEFAULT_TTL, posts: [],
        ...previous, checked: Date.now(), problem: error.message,
      });
    } finally {
      fetching.delete(url);
    }
  })();
  fetching.set(url, fetched);
  return fetched;
}

// Fetches a few feeds at a time, and shows each one's posts as it arrives. A site that's
// down only holds up its own place in the line.
async function refresh({ all = false } = {}) {
  const due = sources().filter(({ url }) => {
    const feed = feeds.get(url);
    return !fetching.has(url) && (all || !feed || Date.now() - feed.checked >= feed.ttl * 60_000);
  });
  // Any that failed last time go to the back.
  due.sort((a, b) => !!feeds.get(a.url)?.problem - !!feeds.get(b.url)?.problem);
  waiting += due.length;
  const worker = async () => {
    for (let next = due.shift(); next; next = due.shift()) {
      // "no-cache" still lets the server answer "not modified", so a manual refresh stays cheap.
      await refreshFeed(next, all ? "no-cache" : "default");
      waiting -= 1;
      renderSoon();
    }
  };
  await Promise.all(Array.from({ length: AT_ONCE }, worker));
}

let redraw = null;
function renderSoon() {
  redraw ??= setTimeout(() => {
    redraw = null;
    render();
  }, REDRAW);
}

async function loadParent(guid) {
  parents.set(guid, "loading");
  render();
  try {
    const subscription = await resolve(tagDomain(guid));
    const look = async (url) => {
      const feed = parseFeed((await get(url)).text, { ...subscription, url });
      return { feed, post: feed.posts.find((p) => p.guid === guid) };
    };
    const { feed, post } = await look(subscription.url);
    const archive = !post && feed.archives ? await archiveFor(guid, feed.archives) : null;
    const found = post ?? (archive ? (await look(archive)).post : null);
    parents.set(guid, found ?? "missing");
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
  if (parent?.guid) return el("div", { className: "parent" }, drawByline(parent), drawBody(bodyOf(parent), 200));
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
  const body = bodyOf(post);
  const length = body.reduce((sum, p) => sum + p.text.length, 0);
  const open = expanded.has(post.key);
  const article = el("article", {},
    drawByline(post),
    post.replyTo ? drawParent(post.replyTo, known) : null,
    post.title ? el("h2", {}, post.link ? anchor(post.title, post.link) : post.title) : null,
    drawBody(body, open ? Infinity : LONG));
  const actions = el("div", { className: "actions" });
  if (length > LONG) {
    actions.append(button(open ? "Show less" : "Show more", () => {
      open ? expanded.delete(post.key) : expanded.add(post.key);
      render();
    }, "link"));
  }
  // Only a post with an ID from its own domain can be replied to.
  const host = new URL(post.base).host;
  const claimed = tagDomain(post.guid);
  const domain = claimed && (post.key === post.guid || host === claimed || host.endsWith(`.${claimed}`)) ? claimed : null;
  if (domain && signedInAs()) {
    const excerpt = body.map((p) => p.text).join("").slice(0, 80);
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

// ---- Choosing what's on the page ----

// Newest first. Someone's own page has only their posts.
function candidates() {
  const posts = visiting ? visiting.feed?.posts ?? [] : sources().flatMap(({ url }) => feeds.get(url)?.posts ?? []);
  return [...new Map(posts.map((post) => [post.key, post])).values()].sort((a, b) => sortTime(b) - sortTime(a));
}

// Posts arrive while you read. At the top of the page they simply appear. Further down,
// that would move what you're reading, so they wait behind a button.
const reading = () => scrollY > 80 || $("timeline").contains(document.activeElement);

function choose({ fresh }) {
  const all = candidates();
  if (fresh || !shown.size || visiting || !reading()) {
    shown = new Set(all.slice(0, Math.max(PAGE, shown.size)).map((p) => p.key));
  }
  const posts = all.filter((p) => shown.has(p.key));
  const last = all.indexOf(posts.at(-1));
  return { all, posts, last, arrived: last + 1 - posts.length };
}

async function showOlder() {
  const { all, last } = choose({});
  let next = all.slice(last + 1, last + 1 + PAGE);
  if (!next.length && visiting?.feed.older) next = await loadOlder(visiting);
  next.forEach((post) => shown.add(post.key));
  render();
}

// Opens a person's older files, one at a time, until there's something new to show.
async function loadOlder(page) {
  const { feed, subscription } = page;
  page.opened ??= new Set();
  for (let i = 0; i < ARCHIVES && feed.older && !page.opened.has(feed.older); i += 1) {
    const archive = parseFeed((await get(feed.older)).text, { ...subscription, url: feed.older });
    page.opened.add(feed.older);
    const have = new Set(feed.posts.map((p) => p.guid));
    const found = archive.posts.filter((p) => !have.has(p.guid));
    feed.posts = [...feed.posts, ...found];
    feed.older = archive.older;
    if (found.length) return found.sort((a, b) => sortTime(b) - sortTime(a)).slice(0, PAGE);
  }
  if (page.opened.has(feed.older)) feed.older = null;   // going round in circles
  return [];
}

// The posts being replied to, if they're in a feed you follow or on this page. The key
// only matches the ID when the post came from the domain in it, so fakes don't count.
function originals(posts) {
  const wanted = new Set(posts.map((p) => p.replyTo).filter(Boolean));
  const found = new Map();
  const look = (post) => { if (wanted.has(post.guid) && post.key === post.guid) found.set(post.guid, post); };
  if (wanted.size) for (const { url } of sources()) feeds.get(url)?.posts.forEach(look);
  if (wanted.size) visiting?.feed?.posts.forEach(look);
  return found;
}

// Leaves posts that haven't changed alone, so redrawing doesn't lose your place.
const drawn = new Map();   // post key -> { signature, node }

function place(posts, known) {
  const nodes = posts.map((post) => {
    const parent = post.replyTo && (known.get(post.replyTo) ?? parents.get(post.replyTo));
    const signature = JSON.stringify([post.html, post.title, post.author, post.updated, sortTime(post), expanded.has(post.key),
      confirming === post.key, signedInAs(), parent?.guid ? [parent.html, parent.author] : parent]);
    const before = drawn.get(post.key);
    if (before?.signature === signature) return before.node;
    const node = drawPost(post, known);
    drawn.set(post.key, { signature, node });
    return node;
  });
  const keep = new Set(nodes);
  for (const [key, { node }] of drawn) if (!keep.has(node)) drawn.delete(key);
  for (const node of [...$("timeline").children]) if (!keep.has(node)) node.remove();
  nodes.forEach((node, i) => {
    const there = $("timeline").children[i];
    if (there !== node) $("timeline").insertBefore(node, there ?? null);
  });
}

// Pass fresh to bring in anything that's waiting, wherever the reader is on the page.
function render({ fresh = false } = {}) {
  const { all, posts, last, arrived } = choose({ fresh });
  place(posts, originals(posts));

  $("empty").hidden = !!posts.length || (visiting && !visiting.feed);
  $("empty").textContent = waiting && !visiting ? "Loading…"
    : visiting || sources().length ? "No posts yet." : "Follow someone and their posts will show up here.";
  $("arrived").hidden = !arrived;
  $("arrived").textContent = arrived === 1 ? "1 new post" : `${arrived} new posts`;
  $("older").hidden = !(last + 1 < all.length || visiting?.feed?.older);

  $("following").hidden = !!visiting;
  $("person").hidden = !visiting;
  document.body.classList.toggle("visiting", !!visiting);
  if (visiting) drawPerson();
  $("count").textContent = following().length;
  $("subscriptions").replaceChildren(...following().map((s) => {
    const feed = feeds.get(s.url);
    return el("li", {},
      el("div", {},
        anchor(s.handle ?? feed?.title ?? s.url, pageOf(addressOf(s))),
        s.handle || !feed?.title || feed.title === s.url ? null : el("span", { className: "where", textContent: s.url }),
        feed?.problem ? el("span", { className: "problem", textContent: feed.problem }) : null),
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
  shown = new Set();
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
    await refreshFeed(subscription, "default");
    const feed = feeds.get(subscription.url);
    if (feed.problem && !here.feed) throw new Error(feed.problem);
    // A copy, because older posts get added to it.
    Object.assign(here, { subscription, feed: { ...feed } });
    if (visiting === here) say("", false, "person-status");
  } catch (error) {
    here.problem = error.message;
  }
  // They may have clicked on someone else while this one was loading.
  if (visiting === here) render();
}

$("person-follow").addEventListener("click", () => change($("person-follow"), "person-status", async () => {
  const { subscription, address } = visiting;
  if (isFollowed(subscription.url)) {
    await unfollow(subscription.url);
    return `Unfollowed ${address}.`;
  }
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
    render({ fresh: true });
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
  render({ fresh: true });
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
  own = handle ? { url: ownFeed(), handle } : null;
  await sync();
  if (own) {
    await fetching.get(own.url);   // one that's already under way may be too old
    await refreshFeed(own, "no-cache");
  }
  if (visiting && addressOf(visiting.subscription ?? {}) === handle && own) {
    Object.assign(visiting, { feed: { ...feeds.get(own.url) }, opened: undefined });
  }
  render({ fresh: true });
  refresh();   // not waited for, because one slow feed shouldn't hold everything up
}

$("arrived").addEventListener("click", () => {
  scrollTo(0, 0);
  render({ fresh: true });
  $("timeline").querySelector("a")?.focus({ preventScroll: true });
});

$("older").addEventListener("click", async () => {
  $("older").disabled = true;
  $("older-status").textContent = "";
  try {
    await showOlder();
  } catch (error) {
    $("older-status").textContent = error.message;
  } finally {
    $("older").disabled = false;
  }
});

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
