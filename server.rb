# frozen_string_literal: true

# A small server that lets the timeline page post to your feed.
#
#   GET    /                   a homepage that links to the feed
#   GET    /social.xml         the feed, with your newest posts
#   GET    /social-….xml       older posts, and the list of which file has what
#   GET    /timeline.html      the client
#   GET    /session            who's signed in
#   POST   /posts              add a post         { text, reply_to }
#   GET    /posts/:id          a post's text, to edit it
#   PATCH  /posts/:id          change a post      { text }
#   DELETE /posts/:id          remove a post
#   GET    /following          the feeds you follow
#   POST   /following          follow feeds       { feeds: [{ url, handle }] }
#   DELETE /following          unfollow a feed    { url }
#   GET    /fetch?url=…        an ordinary feed, which a browser may not read directly
#   POST   /publish            publish again, if it failed the first time
#
# Signing in uses a passkey. Adding a passkey, editing and deleting all need one
# that was used in the last ten minutes.
#
# The README lists the settings.

require "sinatra/base"
require "webauthn"
require_relative "lib/feed"
require_relative "lib/fetcher"
require_relative "lib/following"
require_relative "lib/vault"

class FeedServer < Sinatra::Base
  MAX_BODY = 64 * 1024
  MAX_TEXT = 10_000
  POSTS_PER_HOUR = 60
  CLIENT = File.expand_path("client", __dir__)
  PAGE_POLICY = "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self' https:; " \
                "base-uri 'none'; form-action 'none'; frame-ancestors 'none'"

  set :environment, :production
  set :show_exceptions, false
  set :raise_errors, false
  set :static, false
  # Feeds and pages shrink to about a fifth of their size. Private answers are left alone.
  use Rack::Deflater, include: %w[application/rss+xml text/html text/css text/javascript]
  # Off because this server does its own, stricter version of these checks (see `before`).
  set :protection, except: %i[http_origin json_csrf remote_token]

  class << self
    attr_reader :feed, :fetcher, :following, :vault, :handle, :origin, :passkeys

    def configure_from_env
      @handle = Settings.handle
      @origin = Settings.setting("FEED_ORIGIN").downcase.chomp("/")
      unless @origin.match?(%r{\Ahttps://[^/]+\z|\Ahttp://localhost(:\d+)?\z})
        raise Failure, "FEED_ORIGIN should look like https://social.example.net"
      end

      @feed = Settings.local_feed
      @fetcher = Fetcher.new(agent: "Feedline (+#{@origin}/)")
      auth = Settings.setting("FEED_AUTH", "data/auth.json")
      @vault = Vault.new(auth)
      @following = Following.new(File.join(File.dirname(auth), "following.opml"))
      @passkeys = WebAuthn::RelyingParty.new(origin: @origin, id: URI(@origin).host, name: "#{@handle} feed")
      prepare
      self
    end

    def prepare
      @feed.pull unless @feed.exist?
      @feed.create(Feed.blank(@handle, Settings.name).to_s) unless @feed.exist?
      warn_about_old_handle
      return unless @vault.empty?

      warn "No passkey yet. Open #{@origin}/timeline.html and enter this setup code: #{@vault.new_setup_code}"
    end
  end

  # IDs contain the handle, and clients ignore posts whose ID names someone else.
  def self.warn_about_old_handle
    id = Feed.new(@feed.read, @handle).ids.compact.first or return
    old = id[/\Atag:([^,]+),/, 1]
    return if old.nil? || old == @handle

    warn "WARNING: these posts belong to #{old}, but FEED_HANDLE is #{@handle}, so other people won't see them. " \
         "Change it back, or begin a new feed. The README explains how."
  end

  helpers do
    def feed = settings.feed
    def vault = settings.vault
    def following = settings.following
    def passkeys = settings.passkeys
    def session_now = @session_now ||= vault.session(cookie("session"))

    # Over HTTPS, the __Host- prefix makes the browser refuse a copy set by another subdomain.
    def secure? = settings.origin.start_with?("https:")
    def cookie_name(name) = secure? ? "__Host-#{name}" : name
    def cookie(name) = request.cookies[cookie_name(name)]

    def set_cookie(name, value, life)
      response.set_cookie(cookie_name(name), value:, path: "/", max_age: life.to_s,
                                             httponly: true, secure: secure?, same_site: :strict)
    end

    def json(data, code = 200)
      content_type :json
      cache_control :no_store
      halt code, JSON.generate(data)
    end

    def refuse(code, message, **more) = json({ error: message, **more }, code)

    def input
      @input ||= begin
        body = request.body.read(MAX_BODY + 1).to_s
        refuse 413, "That's too long." if body.bytesize > MAX_BODY
        data = JSON.parse(body.empty? ? "{}" : body)
        refuse 400, "Expected a JSON object." unless data.is_a?(Hash)
        data
      rescue JSON::ParserError
        refuse 400, "Expected a JSON object."
      end
    end

    def text
      value = input["text"]
      refuse 422, "There's nothing to post." unless value.is_a?(String) && !value.strip.empty?
      refuse 422, "That's longer than #{MAX_TEXT} characters." if value.length > MAX_TEXT
      value
    end

    def signed_in! = session_now || refuse(401, "Please sign in.")

    def verified!
      signed_in!
      refuse 403, "Please use your passkey again.", verify: true unless session_now.verified?
    end

    def challenge(options, purpose)
      set_cookie "challenge", vault.seal_challenge(options.challenge, purpose), Vault::CHALLENGE_LIFE
      json options.as_json
    end

    def challenge_for(purpose)
      vault.open_challenge(cookie("challenge"), purpose) || refuse(400, "That took too long. Please try again.")
    end

    def start_session
      vault.end_session(cookie("session")) if cookie("session")
      set_cookie "session", vault.start_session, Vault::SESSION_LIFE
      json signed_in: true, handle: settings.handle, feed: "/#{feed.name}"
    end

    # Readable by anyone's client.
    def show_feed(part = nil)
      headers "Access-Control-Allow-Origin" => "*"
      content_type "application/rss+xml", charset: "utf-8"
      cache_control :public, max_age: 60
      xml = feed.read(part)
      etag Digest::SHA256.hexdigest(xml), :weak
      xml
    end

    def show_following = json(following: following.list.map(&:to_h))

    # A post that's saved but not online yet is still a success, with a warning.
    def publish(result = {})
      feed.publish
      json result.merge(published: true)
    rescue NotPublished
      json result.merge(published: false)
    end

    def page(name, type)
      content_type type, charset: "utf-8"
      headers "Content-Security-Policy" => PAGE_POLICY, "X-Frame-Options" => "DENY"
      cache_control :no_cache
      send_file File.join(CLIENT, name), type: nil
    end
  end

  before do
    headers "X-Content-Type-Options" => "nosniff", "Referrer-Policy" => "no-referrer"
    next if request.get? || request.head?

    # Only this server's own pages may change anything.
    refuse 403, "That request came from another site." unless request.env["HTTP_ORIGIN"] == settings.origin
    refuse 415, "Expected JSON." unless request.media_type == "application/json"
  end

  # ---- Public: readable by anyone's client ----

  get "/" do
    headers "Access-Control-Allow-Origin" => "*"
    content_type :html, charset: "utf-8"
    headers "Content-Security-Policy" => PAGE_POLICY, "X-Frame-Options" => "DENY"
    name = CGI.escapeHTML(Settings.name)
    handle = CGI.escapeHTML(settings.handle)
    <<~HTML
      <!DOCTYPE html>
      <html lang="en">
      <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>#{name}</title>
      <link rel="alternate" type="application/rss+xml" title="Posts" href="/#{feed.name}">
      <link rel="stylesheet" href="/timeline.css">
      </head>
      <body class="home">
      <h1>#{name}</h1>
      #{"<p class=\"handle\">#{handle}</p>" unless name == handle}
      <p><a class="button" href="/timeline.html##{handle}">Read my posts</a></p>
      <p>To follow me, add <b>#{handle}</b> in your own timeline, or <a href="/#{feed.name}">subscribe to the feed</a> in any feed reader.</p>
      <p class="owner"><a href="/timeline.html">This is my site. Take me to my timeline.</a></p>
      </body>
      </html>
    HTML
  end

  # Whatever FEED_FILE is called, and the archives beside it.
  get %r{/([\w.-]+)} do |name|
    pass unless name.start_with?(File.basename(feed.name, ".*"))
    next show_feed if name == feed.name

    part = name.delete_prefix("#{File.basename(feed.name, ".*")}-").delete_suffix(File.extname(feed.name))
    pass unless part.match?(LocalFeed::PART) && name == feed.name(part) && feed.exist?(part)
    show_feed part
  end

  get("/timeline.html") { page "timeline.html", "text/html" }
  get("/timeline.css") { page "timeline.css", "text/css" }
  get(%r{/(timeline|posting|following)\.js}) { |name| page "#{name}.js", "text/javascript" }

  # ---- Signing in ----

  get "/session" do
    json feed_server: true, signed_in: !session_now.nil?, needs_setup: vault.empty?, handle: settings.handle,
         feed: "/#{feed.name}"
  end

  post "/session/options" do
    challenge passkeys.options_for_authentication(user_verification: "required"), "sign in"
  end

  post "/session" do
    expected = challenge_for("sign in")
    given = WebAuthn::Credential.from_get(input["credential"], relying_party: passkeys)
    known = vault.passkey(given.id) or refuse 401, "That passkey isn't registered here."
    given.verify(expected, public_key: known["public_key"], sign_count: known["sign_count"], user_verification: true)
    vault.use_challenge(expected) or refuse 400, "Please try again."
    vault.used_passkey(given.id, given.sign_count.to_i)
    start_session
  end

  delete "/session" do
    vault.end_session(cookie("session"))
    set_cookie "session", "", 0
    json signed_in: false
  end

  # Adding a passkey takes the setup code, or a passkey that's already registered.
  def may_add_passkey!
    return if input["code"] && vault.setup_code?(input["code"])

    refuse 403, "That setup code isn't right." if input["code"]
    verified!
  end

  post "/passkeys/options" do
    may_add_passkey!
    challenge passkeys.options_for_registration(
      user: { id: vault.user_id, name: settings.handle, display_name: settings.handle },
      exclude: vault.passkeys.map { |key| key["id"] },
      authenticator_selection: { resident_key: "required", user_verification: "required" }
    ), "add passkey"
  end

  post "/passkeys" do
    may_add_passkey!
    expected = challenge_for("add passkey")
    given = WebAuthn::Credential.from_create(input["credential"], relying_party: passkeys)
    given.verify(expected, user_verification: true)
    vault.use_challenge(expected) or refuse 400, "Please try again."
    vault.add_passkey(id: given.id, public_key: given.public_key, sign_count: given.sign_count.to_i,
                      setup_code: input["code"]) or refuse 403, "That setup code has been used."
    start_session
  end

  # ---- Posting ----

  post "/posts" do
    signed_in!
    reply_to = input["reply_to"]
    refuse 422, "That isn't a post ID." unless reply_to.nil? || (reply_to.is_a?(String) && reply_to.match?(Feed::TAG))
    id = feed.change(settings.handle) do |posts|
      refuse 429, "That's a lot of posts. Try again in an hour." if posts.count_since(Time.now - 3600) >= POSTS_PER_HOUR
      posts.add(text, reply_to:)
    end
    publish id:
  end

  get "/posts/:id" do
    signed_in!
    json id: params[:id], text: Posts.new(feed, settings.handle).text(params[:id])
  end

  patch "/posts/:id" do
    verified!
    feed.change(settings.handle) { |posts| posts.edit(params[:id], text) }
    publish id: params[:id]
  end

  delete "/posts/:id" do
    verified!
    feed.change(settings.handle) { |posts| posts.delete(params[:id]) }
    publish id: params[:id]
  end

  post "/publish" do
    signed_in!
    publish
  end

  # ---- Who you follow ----

  get "/following" do
    signed_in!
    show_following
  end

  # Takes several at once, so a browser can hand over the list it kept before you signed in.
  post "/following" do
    signed_in!
    entries = Array(input["feeds"]).filter_map { |data| Following::Entry.from(data) }
    refuse 422, "That isn't a feed address." if entries.empty?
    following.add(entries) or refuse 422, "You can follow up to #{Following::LIMIT} feeds."
    show_following
  end

  delete "/following" do
    signed_in!
    following.remove(input["url"])
    show_following
  end

  # ---- Reading ordinary feeds ----

  # The answer is JSON, never the page itself: a stranger's HTML served from this address
  # could act as you.
  get "/fetch" do
    signed_in!
    refuse 422, "That isn't a feed address." unless params["url"].is_a?(String) && params["url"].length <= 2_000
    page = settings.fetcher.get(params["url"], fresh: params["fresh"] == "1")
    json url: page.url, text: page.text
  rescue Fetcher::Failed => e
    refuse 502, e.message
  end

  # ---- When things go wrong ----

  not_found { json({ error: "There's nothing here." }, 404) unless response.media_type == "application/json" }

  error NotFound do
    refuse 404, env["sinatra.error"].message
  end

  error Failure do
    refuse 500, env["sinatra.error"].message
  end

  error WebAuthn::Error, ArgumentError, TypeError, NoMethodError do
    warn env["sinatra.error"].full_message(highlight: false)
    signing_in = request.path_info.start_with?("/session", "/passkeys")
    signing_in ? refuse(401, "That passkey couldn't be checked.") : refuse(500, "Something went wrong.")
  end

  error do
    warn env["sinatra.error"].full_message(highlight: false)
    refuse 500, "Something went wrong."
  end
end

# `ruby server.rb reset` forgets every passkey, for when you've lost a device.
if $PROGRAM_NAME == __FILE__
  abort "To start the server, run: bundle exec puma\nIf you've lost a passkey: ruby server.rb reset" unless ARGV == ["reset"]

  code = Vault.new(Settings.setting("FEED_AUTH", "data/auth.json")).reset
  puts "Every passkey was removed and everyone was signed out.\nNew setup code: #{code}"
end
