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

## With the server

The server has to be reached over HTTPS, because passkeys require it. Most app hosts do
that for you. On your own machine, `http://localhost:9292` works too.

1. Set these on the host:

   ```sh
   FEED_HANDLE=example.net                  # who you are
   FEED_ORIGIN=https://social.example.net   # where the server is reached
   FEED_NAME="Your Name"
   FEED_FILE=/data/social.xml               # both on a disk that survives restarts
   FEED_AUTH=/data/private/auth.json        # keep this one private
   ```

2. Start it. It prints a setup code the first time.

   ```sh
   bundle install
   bundle exec puma
   ```

3. Open `https://social.example.net/timeline.html`, enter the code and create a passkey.

4. If your handle is a different address from the server, as it is here, add this to the
   `<head>` of `https://example.net/`, above any other feed link. That page also has to
   send the header `Access-Control-Allow-Origin: *`.

   ```html
   <link rel="alternate" type="application/rss+xml" title="Posts" href="https://social.example.net/social.xml">
   ```

Lost a device? Run `ruby server.rb reset` with the same settings. It removes every
passkey, signs everyone out and prints a new setup code.

Passkeys belong to the address in `FEED_ORIGIN`. If that changes, you'll need to reset.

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
./post.rb list 2026-11    # a month's posts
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

## Older posts

`social.xml` keeps your newest 100 posts, so it stays small. Every post is also in a file
for its month, such as `social-2026-12.xml`, which is why the commands above use
`social*.xml`. Clients open those files for "Show older posts", and to find the post an old
reply was about.

If your host doesn't compress files by itself, look for a setting. It makes feeds about
six times smaller. The server here does it for you.

## Good to know

- Feeds are cached, so a new post can take a few minutes to reach other people.
- Deleting removes a post from your feed, but not from anyone's copy of it.
- A feed that doesn't send the header above can't be read by this page. Most ordinary
  blogs don't send it. Atom feeds aren't supported either.

## Tests

```sh
bundle exec ruby test/feed_test.rb
bundle exec ruby test/posts_test.rb
bundle exec ruby test/server_test.rb
```
