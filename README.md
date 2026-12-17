# A social network from DNS and RSS

Your posts are an RSS file on your own domain, and your domain is your handle. The
timeline is a page that fetches the feeds you follow and merges them by time. Nothing
sits in the middle.

There are two ways to run it, and people on either can follow each other:

| | Post from | You need |
| --- | --- | --- |
| **With the server** | The timeline page, on any device | Somewhere to run a small Ruby app |
| **Without it** | A terminal | Any host for static files |

Reading never needs the server. If yours goes down, everyone else is unaffected, and
anyone can still read you if your feed is published elsewhere.

## With the server, on Fly

You need a [Fly](https://fly.io) account and its `fly` command. Pick a name, and it
becomes your handle: `my-feed.fly.dev`.

```sh
git clone https://github.com/philcrissman/feedline
cd feedline
fly launch --copy-config --ha=false --yes --name my-feed
fly logs
```

The log shows a setup code. Open `https://my-feed.fly.dev/timeline.html`, enter the code
and create a passkey. That's it: write your first post.

Keep `--ha=false`. Without it, Fly starts a second machine with a disk of its own, and
your posts would be split between the two.

### Using your own domain

Do this before you post anything you want to keep. Your handle is part of every post, so
changing it later means beginning a new feed.

1. Run `fly certs add social.example.net`, and add the DNS records it asks for.

2. Fill in the three settings in `fly.toml`:

   ```toml
   FEED_NAME = "Your Name"
   FEED_HANDLE = "example.net"
   FEED_ORIGIN = "https://social.example.net"
   ```

3. Set aside anything from trying it out, then deploy and get a new setup code:

   ```sh
   fly ssh console -C "feedline start-over"
   fly deploy
   fly logs
   ```

4. Skip this if your handle and the server have the same address. Otherwise, people need
   to find your feed from `https://example.net/`. Add this to its `<head>`, above any other
   feed link, and have that page send the header `Access-Control-Allow-Origin: *`. With
   CloudFront, the managed response headers policy SimpleCORS does that.

   ```html
   <link rel="alternate" type="application/rss+xml" title="Posts" href="https://social.example.net/social.xml">
   ```

### Looking after it

```sh
fly deploy                                  # after updating the code
fly ssh console -C "feedline reset"         # lost a device, or the setup code
fly ssh console -C "feedline start-over"    # begin a new feed. The old one is kept.
```

`reset` removes every passkey, signs everyone out and prints a new setup code. Your posts
aren't touched.

Fly takes daily snapshots of the disk, but keep a copy of your own too. Your posts are
public, so fetching `social.xml` and its archives is enough to have one.

## With the server, anywhere else

The server has to be reached over HTTPS, because passkeys require it. Either your host
does that, or you put something like Caddy in front.

**With Docker**

```sh
docker build -t feedline .
docker run -d --restart unless-stopped -p 127.0.0.1:8080:8080 -v feedline:/data \
  -e FEED_HANDLE=example.net -e FEED_ORIGIN=https://social.example.net feedline
docker logs --follow $(docker ps -q --filter ancestor=feedline)
```

`docker exec` runs the same `feedline` commands as above.

**On your own computer**, to try it or work on it:

```sh
bundle install
FEED_HANDLE=example.net FEED_ORIGIN=http://localhost:9292 bundle exec puma
```

Then open `http://localhost:9292/timeline.html`.

| Setting | What it is | Default in the container |
| --- | --- | --- |
| `FEED_HANDLE` | Who you are | The address in `FEED_ORIGIN` |
| `FEED_ORIGIN` | Where the server is reached | On Fly, the app's address |
| `FEED_NAME` | Your name | Your handle |
| `FEED_FILE` | Your posts | `/data/social.xml` |
| `FEED_AUTH` | Passkeys. Keep this private. | `/data/private/auth.json` |

### How it's protected

- Signing in takes a passkey with your face, fingerprint or PIN. There's no password.
- Editing, deleting and adding a passkey ask for it again if it's been over ten minutes.
- The session is a cookie that scripts can't read, and only this server's own pages can
  use it. Other people's clients can read your feed, but can't post to it.
- Posts come from strangers, so the page never treats them as HTML.

## Without the server

`post.rb` edits a local file, then runs a command of yours to put it online.

### GitHub Pages

This is free for public repos. Your handle can be your own domain or
`your-name.github.io`.

1. Clone the repo that holds your site, and copy the files from `client/` into it.

2. Tell the script about your feed, for example in `~/.zshrc`:

   ```sh
   export FEED_HANDLE=example.net
   export FEED_NAME="Your Name"
   export FEED_FILE=~/code/my-site/social.xml
   export FEED_PULL='git pull -q --ff-only'
   export FEED_PUBLISH='git add 'social*.xml' && { git diff --cached --quiet || git commit -qm "Update feed"; } && git push -q'
   ```

3. Add this to the `<head>` of your homepage, above any other feed link:

   ```html
   <link rel="alternate" type="application/rss+xml" title="Posts" href="/social.xml">
   ```

4. Commit and push the homepage and the client, then post something:

   ```sh
   ./post.rb init
   ./post.rb "It's a blog, but short."
   ```

5. Check that other people's clients can read your feed. This should print
   `access-control-allow-origin: *`, and your homepage needs it too.

   ```sh
   curl -sI https://example.net/social.xml | grep -i access-control
   ```

### Other hosts

Change the two commands, and make sure the host sends that header for the homepage and
the feed.

```sh
# A server you can SSH to
export FEED_PULL="rsync -t 'me@example.net:/var/www/social*.xml' ."
export FEED_PUBLISH='rsync -t social*.xml me@example.net:/var/www/'

# S3. With CloudFront, the managed response headers policy SimpleCORS adds the header.
export FEED_PULL='aws s3 sync --quiet --exclude "*" --include "social*.xml" s3://my-bucket .'
export FEED_PUBLISH='aws s3 sync --quiet --exclude "*" --include "social*.xml" --cache-control max-age=60 . s3://my-bucket'
```

`FEED_PULL` is only needed if you post from more than one machine. With git, a post from
an out-of-date copy is refused. With the others, two posts at the same moment can still
overwrite each other.

The server understands both commands as well, so it can publish your feed to another host.

### Commands

```sh
./post.rb "Hello, web."
./post.rb reply tag:example.org,2026-12-16:143400Z "Agreed."
./post.rb edit tag:example.net,2026-12-16:144100Z "Hello again, web."
./post.rb delete tag:example.net,2026-12-16:144100Z
./post.rb list            # your newest posts
./post.rb list 2026-11    # posts from a year, month or day
./post.rb publish    # try again if publishing failed
```

## Finding people

- Click a name to see that person's posts, whether or not you follow them, and follow or
  unfollow them there. The page has its own address, such as `timeline.html#example.net`,
  so you can share it.
- Write `@example.net` in a post to mention someone. It becomes a link to their page.
  Nothing is fetched from their domain until somebody clicks it.

With the server, the list of who you follow is kept there, so it's the same on all your
devices. Anyone you followed before signing in is added to it. It's private, and stored as
OPML in `following.opml`, next to `FEED_AUTH`. Without the server, each browser keeps its
own list.

## Ordinary blogs

You can follow any RSS or Atom feed, so this is a feed reader too. Type a blog's address,
or paste its feed's URL.

Most blogs don't let a web page read them, so your server fetches those for you. Only you
can use it for this, while you're signed in. It reads public HTTPS sites only, never
private addresses near the server, and it asks each site again at most every five minutes
unless you press Refresh.

## Older posts

`social.xml` keeps your newest 100 posts, so it stays small. Every post is also in an
archive, such as `social-2026-12-03.xml`, named for the day it starts. When one has 500
posts or reaches 500 KB, the next post starts another. `social-archives.xml` lists them.

Clients use these for "Show older posts", and to find the post an old reply was about.
They're why the commands above use `social*.xml`.

If your host doesn't compress files by itself, look for a setting. It makes feeds about
six times smaller. The server here does it for you.

## Good to know

- Feeds are cached, so a new post can take a few minutes to reach other people.
- Deleting removes a post from your feed, but not from anyone's copy of it.
- Without a server of your own, you can only follow feeds that send the header above.

## Tests

```sh
bundle exec ruby test/feed_test.rb
bundle exec ruby test/posts_test.rb
bundle exec ruby test/fetcher_test.rb
bundle exec ruby test/server_test.rb
```
