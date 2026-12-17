# A social network from DNS and RSS

Your posts are an RSS file on your own domain. The timeline is a static page that
fetches the feeds you follow and merges them by time. There is no server.

- `post.rb` adds posts to the feed. It needs Ruby.
- `timeline.html`, `timeline.js` and `timeline.css` are the client. It only reads:
  posting is done with `post.rb`.

Any host works if it can serve files over HTTPS and send one header.

## Set up with GitHub Pages

GitHub Pages is free for public repos. Your handle can be your own domain or
`your-name.github.io`.

1. Clone the repo that holds your site, and copy the three `timeline` files into it.

2. Tell the script about your feed, for example in `~/.zshrc`:

   ```sh
   export FEED_HANDLE=example.net
   export FEED_NAME="Your Name"
   export FEED_FILE=~/code/my-site/social.xml
   export FEED_PULL='git pull -q --ff-only'
   export FEED_PUBLISH='git add social.xml && { git diff --cached --quiet || git commit -qm "Update feed"; } && git push -q'
   ```

3. Add this to the `<head>` of your homepage. If the page already links to your
   blog's feed, put this one above it, because clients use the first.

   ```html
   <link rel="alternate" type="application/rss+xml" title="Posts" href="/social.xml">
   ```

4. Commit and push the homepage and the `timeline` files, then post something:

   ```sh
   ./post.rb init
   ./post.rb "It's a blog, but short."
   ```

5. Check that other people's clients can read your feed:

   ```sh
   curl -sI https://example.net/social.xml | grep -i access-control
   ```

   It should print `access-control-allow-origin: *`. Your homepage needs it too.

6. Open `https://example.net/timeline.html`.

## Other hosts

Change the two commands, and make sure the host sends
`Access-Control-Allow-Origin: *` for the homepage and the feed.

**A server you can SSH to**

```sh
export FEED_PULL='rsync me@example.net:/var/www/social.xml .'
export FEED_PUBLISH='rsync social.xml me@example.net:/var/www/'
```

**S3**

```sh
export FEED_PULL='aws s3 cp --quiet s3://my-bucket/social.xml .'
export FEED_PUBLISH='aws s3 cp --quiet --cache-control max-age=60 social.xml s3://my-bucket/'
```

Put the feed online once before turning on `FEED_PULL`, because there's nothing to
fetch until then. For the header, if CloudFront is in front of the bucket, choose the
managed response headers policy **SimpleCORS** on its default behavior.

`FEED_PULL` is only needed if you post from more than one machine. With git, a post from
an out-of-date copy is refused. With `rsync` or S3, two posts at the same moment can still
overwrite each other.

## Use

```sh
./post.rb "Hello, web."
./post.rb reply tag:example.org,2026-12-16:143400Z "Agreed."
./post.rb list
./post.rb delete tag:example.net,2026-12-16:144100Z
./post.rb publish    # try again if publishing failed
```

"Copy ID to reply" in the timeline gives you the ID.

## Good to know

- Hosts cache files, so a new post can take a few minutes to appear.
- Who you follow is saved in your browser, so each device has its own list.
- A feed that doesn't send the header above can't be read by this page. Most ordinary
  blogs don't send it. Atom feeds aren't supported either.
- Post text is treated as plain text. Web addresses become links in the timeline.
