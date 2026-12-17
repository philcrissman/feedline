# A social network from DNS and RSS

Your posts are an RSS file on your own domain. The timeline is a static page that
fetches the feeds you follow and merges them by time. There is no server.

- `post.rb` adds posts to the feed in your S3 bucket. It needs Ruby and the AWS CLI.
- `timeline.html`, `timeline.js` and `timeline.css` are the client.

## Set up

1. Tell the script where your feed lives, for example in `~/.zshrc`:

   ```sh
   export FEED_HANDLE=example.net
   export FEED_BUCKET=your-bucket-name
   export FEED_NAME="Your Name"
   ```

2. Create the feed and post something:

   ```sh
   ./post.rb init
   ./post.rb "It's a blog, but short."
   ```

3. Add this to the `<head>` of your homepage. If the page already links to your
   blog's feed, put this one above it, because clients use the first.

   ```html
   <link rel="alternate" type="application/rss+xml" title="Posts" href="https://example.net/social.xml">
   ```

4. Let other people's clients read the homepage and the feed. Both need this header:

   ```
   Access-Control-Allow-Origin: *
   ```

   With CloudFront, edit the distribution's default behavior and choose the managed
   response headers policy **SimpleCORS**.

5. Upload the client, then open `https://example.net/timeline.html`:

   ```sh
   for f in timeline.html timeline.js timeline.css; do
     aws s3 cp "$f" "s3://$FEED_BUCKET/$f"
   done
   ```

Check the header with:

```sh
curl -sI -H "Origin: https://example.org" https://example.net/social.xml | grep -i access-control
```

## Use

```sh
./post.rb "Hello, web."
./post.rb reply tag:example.org,2026-12-16:143400Z "Agreed."
./post.rb list
./post.rb delete tag:example.net,2026-12-16:144100Z
```

"Copy ID to reply" in the timeline gives you the ID. To try things without S3, set
`FEED_FILE=social.xml` and the script writes to that file instead.

## Good to know

- The feed is cached for 60 seconds, so a new post can take a minute to appear.
- Who you follow is saved in your browser, so each device has its own list.
- A feed that doesn't send the header above can't be read by this page. Most ordinary
  blogs don't send it. Atom feeds aren't supported either.
- Post text is treated as plain text. Web addresses become links in the timeline.
