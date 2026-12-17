# frozen_string_literal: true

require "minitest/autorun"
require "minitest/mock"
require "rack/test"
require "tmpdir"
require "webauthn/fake_client"
require_relative "../server"

class ServerTest < Minitest::Test
  include Rack::Test::Methods

  ORIGIN = "https://social.example.net"

  def app = FeedServer

  def setup
    @dir = Dir.mktmpdir
    @clock = Time.now.to_i
    configure
    @key = WebAuthn::FakeClient.new(ORIGIN)
  end

  def teardown = FileUtils.remove_entry(@dir)

  def configure(**env)
    ENV.delete_if { |name, _| name.start_with?("FEED_") }
    ENV.update("FEED_HANDLE" => "example.net", "FEED_ORIGIN" => ORIGIN, "FEED_FILE" => "#{@dir}/social.xml",
               "FEED_AUTH" => "#{@dir}/private/auth.json", **env.transform_keys(&:to_s))
    _, log = capture_io { FeedServer.configure_from_env }
    @code = log[/setup code: (\S+)/, 1]
    clock = -> { @clock }
    FeedServer.vault.instance_variable_set(:@clock, clock)
  end

  def send_json(method, path, data = {}, origin: ORIGIN, type: "application/json")
    headers = { "CONTENT_TYPE" => type, "HTTPS" => "on" }
    headers["HTTP_ORIGIN"] = origin if origin
    custom_request(method, "https://social.example.net#{path}", data.is_a?(String) ? data : JSON.generate(data), headers)
    reply
  end

  def reply = JSON.parse(last_response.body)
  def status = last_response.status
  def read(path) = get("https://social.example.net#{path}")
  def posts = Feed.new(File.read("#{@dir}/social.xml"), "example.net").list.map(&:last)

  def register(key = @key, code: @code, verified: true)
    options = send_json("POST", "/passkeys/options", { code: })
    return unless status == 200

    credential = key.create(challenge: options["challenge"], rp_id: "social.example.net", user_verified: verified)
    send_json("POST", "/passkeys", { code:, credential: })
  end

  def sign_in(key = @key, verified: true)
    options = send_json("POST", "/session/options")
    credential = key.get(challenge: options["challenge"], rp_id: "social.example.net", user_verified: verified)
    send_json("POST", "/session", { credential: })
    credential
  end

  # ---- Normal use ----

  def test_register_post_edit_delete
    register
    assert_equal 200, status, last_response.body
    id = send_json("POST", "/posts", { text: "hello\n<b>" })["id"]
    assert_equal ["hello\n<b>"], posts
    read "/posts/#{Rack::Utils.escape(id)}"
    assert_equal "hello\n<b>", reply["text"]
    send_json("PATCH", "/posts/#{Rack::Utils.escape(id)}", { text: "better" })
    assert_equal ["better"], posts
    send_json("DELETE", "/posts/#{Rack::Utils.escape(id)}")
    assert_equal 200, status
    assert_empty posts
  end

  def test_signing_in_again_later
    register
    clear_cookies
    send_json("POST", "/posts", { text: "no" })
    assert_equal 401, status
    sign_in
    assert_equal 200, status, last_response.body
    send_json("POST", "/posts", { text: "yes", reply_to: "tag:example.org,2026-12-16:143400Z" })
    assert_equal ["yes"], posts
  end

  def test_public_pages_can_be_read_by_other_sites_and_private_ones_cannot
    %w[/ /social.xml].each do |path|
      read path
      assert_equal "*", last_response.headers["Access-Control-Allow-Origin"]
    end
    read "/social.xml"
    get "https://social.example.net/social.xml", {}, "HTTP_IF_NONE_MATCH" => last_response.headers["ETag"]
    assert_equal 304, status
    %w[/session /timeline.html /timeline.js /posting.js /following.js /timeline.css].each do |path|
      read path
      assert_equal 200, status, path
      assert_nil last_response.headers["Access-Control-Allow-Origin"]
    end
    %w[/data/auth.json /server.rb /../server.rb /client.js].each { |path| read(path); assert_equal 404, status, path }
  end

  def test_archives_are_public_and_compressed
    register
    old = FeedServer.feed.change("example.net") do |feed|
      Array.new(150) { |i| feed.add("post #{i} #{"word " * 20}", now: Time.utc(2026, 1, 1) + (i * 43_200)) }
    end.first
    get "https://social.example.net/social-2026-01-01.xml", {}, "HTTP_ACCEPT_ENCODING" => "gzip"
    assert_equal 200, status
    assert_equal "*", last_response.headers["Access-Control-Allow-Origin"]
    assert_equal "gzip", last_response.headers["Content-Encoding"]
    xml = Zlib.gunzip(last_response.body)
    assert_includes xml, old
    assert_operator last_response.body.bytesize, :<, xml.bytesize / 5
    get "https://social.example.net/social-2026-01-01.xml", {}, "HTTP_IF_NONE_MATCH" => last_response.headers["ETag"]
    assert_equal 304, status
    %w[/social-2025-01-01.xml /social-2026-01.xml /social-../x.xml /social.xml.lock /social-2026-01-01.xml.lock /social /social-.xml].each do |path|
      read path
      assert_equal 404, status, path
    end
    read "/social-archives.xml"
    assert_includes last_response.body, "social-2026-01-01.xml"
    assert_equal "*", last_response.headers["Access-Control-Allow-Origin"]
    path = "/posts/#{Rack::Utils.escape(old)}"
    send_json("PATCH", path, { text: "an old post, edited" })
    read path
    assert_equal "an old post, edited", reply["text"]
    send_json("DELETE", path)
    assert_equal 200, status
    read "/social-2026-01-01.xml"
    refute_includes last_response.body, old
  end

  def test_private_answers_are_not_compressed
    get "https://social.example.net/session", {}, "HTTP_ACCEPT_ENCODING" => "gzip"
    assert_nil last_response.headers["Content-Encoding"]
  end

  def test_a_post_is_kept_when_publishing_fails
    configure(FEED_PUBLISH: "false")
    register
    assert_equal false, send_json("POST", "/posts", { text: "kept" })["published"]
    assert_equal 200, status
    assert_equal ["kept"], posts
  end

  def test_following_is_kept_on_the_server
    register
    bob = { "url" => "https://bob.example/social.xml", "handle" => "bob.example" }
    blog = { "url" => "https://blog.example/?a=1&b=<2>".gsub(/[<>]/, ""), "handle" => nil }
    send_json("POST", "/following", { feeds: [bob] })
    send_json("POST", "/following", { feeds: [bob, blog, { url: "javascript:alert(1)" }, 5] })
    assert_equal [bob, blog], reply["following"]
    send_json("DELETE", "/following", { url: bob["url"] })
    read "/following"
    assert_equal [blog], reply["following"]
    assert_equal "600", (File.stat("#{@dir}/private/following.opml").mode & 0o777).to_s(8)
  end

  def test_bad_feed_addresses_are_refused
    register
    [nil, [], "x", [{ url: "http://bob.example/" }], [{ url: "https://" }], [{ url: "file:///etc/passwd" }],
     [{ url: "https://a.example/ x" }], [{ url: "https://a.example/", handle: "a.example/\"><x" }],
     [{ url: "https://a.example/#{'x' * 2_000}" }]].each do |feeds|
      send_json("POST", "/following", { feeds: })
      assert_equal 422, status, feeds.inspect[0, 60]
    end
    send_json("POST", "/following", { feeds: Array.new(1_001) { |i| { url: "https://a.example/#{i}" } } })
    assert_equal 422, status
    read "/following"
    assert_empty reply["following"]
  end

  def test_changing_the_handle_is_noticed
    FeedServer.feed.change("example.net") { |feed| feed.add("mine") }
    ENV["FEED_HANDLE"] = "other.example"
    _, log = capture_io { FeedServer.configure_from_env }
    assert_match(/posts belong to example.net, but FEED_HANDLE is other.example/, log)
  end

  def test_reading_an_ordinary_feed
    register
    page = Fetcher::Page.new("https://blog.example/feed", "<script>x</script>")
    FeedServer.fetcher.stub(:get, page) { read "/fetch?url=https://blog.example/" }
    assert_equal({ "url" => "https://blog.example/feed", "text" => "<script>x</script>" }, reply)
    assert_equal "application/json", last_response.media_type
    assert_equal "nosniff", last_response.headers["X-Content-Type-Options"]
    assert_nil last_response.headers["Access-Control-Allow-Origin"]
    %w[https://127.0.0.1/ https://localhost/ http://example.org/ https://169.254.169.254/].each do |url|
      read "/fetch?url=#{url}"
      assert_equal 502, status, url
      assert reply["error"]
    end
    ["/fetch", "/fetch?url[]=x", "/fetch?url=https://a.example/#{"x" * 2_000}"].each { |path| read(path); assert_equal 422, status, path[0, 30] }
  end

  # ---- Keeping other people out ----

  def test_everything_needs_signing_in
    id = "tag:example.net,2026-12-16:144100Z"
    [["POST", "/posts"], ["PATCH", "/posts/#{id}"], ["DELETE", "/posts/#{id}"], ["POST", "/publish"],
     ["POST", "/following"], ["DELETE", "/following"],
     ["POST", "/passkeys/options"], ["POST", "/passkeys"]].each do |method, path|
      send_json(method, path, { text: "x" })
      assert_equal 401, status, "#{method} #{path}"
    end
    ["/posts/#{id}", "/following", "/fetch?url=https://example.org/"].each { |path| read(path); assert_equal 401, status, path }
  end

  def test_other_sites_cannot_use_your_session
    register
    ["https://evil.example", "https://example.net", "null", nil].each do |origin|
      send_json("POST", "/posts", { text: "forged" }, origin:)
      assert_equal 403, status, origin.inspect
    end
    send_json("POST", "/posts", '{"text":"forged"}', type: "text/plain")
    assert_equal 415, status
    assert_empty posts
  end

  def test_session_cookie_is_locked_down
    register
    cookie = Array(last_response.headers["Set-Cookie"]).join("\n").lines.grep(/__Host-session/).last
    %w[HttpOnly secure SameSite=Strict path=/].each { |flag| assert_match(/#{flag}/i, cookie) }
    refute_includes File.read("#{@dir}/private/auth.json"), cookie[/session=([^;]+)/, 1]
    assert_equal "600", (File.stat("#{@dir}/private/auth.json").mode & 0o777).to_s(8)
  end

  def test_setup_code_must_be_right_and_works_once
    register(code: "wrong")
    assert_equal 403, status
    register
    clear_cookies
    register(WebAuthn::FakeClient.new(ORIGIN))
    assert_equal 403, status
  end

  def test_wrong_passkeys_are_refused
    register
    clear_cookies
    stranger = WebAuthn::FakeClient.new(ORIGIN)
    stranger.create(rp_id: "social.example.net")
    sign_in(stranger)
    assert_equal 401, status
    sign_in(verified: false)
    assert_equal 401, status, "a passkey used without a fingerprint, face or PIN"
  end

  def test_a_sign_in_cannot_be_replayed
    register
    options = send_json("POST", "/session/options")
    cookies = rack_mock_session.cookie_jar.to_hash
    credential = @key.get(challenge: options["challenge"], rp_id: "social.example.net", user_verified: true, sign_count: 0)
    send_json("POST", "/session", { credential: })
    assert_equal 200, status, last_response.body
    clear_cookies
    cookies.each { |name, value| set_cookie("#{name}=#{value}; secure", URI(ORIGIN)) unless name.include?("session") }
    send_json("POST", "/session", { credential: })
    refute_equal 200, status
  end

  def test_challenges_expire_and_cannot_be_swapped
    register
    options = send_json("POST", "/session/options")
    @clock += Vault::CHALLENGE_LIFE + 1
    send_json("POST", "/session", { credential: @key.get(challenge: options["challenge"], rp_id: "social.example.net", user_verified: true) })
    assert_equal 400, status
    assert_nil FeedServer.vault.open_challenge(FeedServer.vault.seal_challenge("x", "add passkey"), "sign in")
    assert_nil FeedServer.vault.open_challenge("#{['["x","sign in",99999999999]'].pack('m0')}.bad", "sign in")
  end

  def test_editing_and_deleting_need_a_recent_passkey
    register
    id = send_json("POST", "/posts", { text: "one" })["id"]
    path = "/posts/#{Rack::Utils.escape(id)}"
    @clock += Vault::VERIFIED_LIFE + 1
    send_json("POST", "/posts", { text: "two" })
    assert_equal 200, status
    assert send_json("DELETE", path)["verify"]
    assert send_json("PATCH", path, { text: "x" })["verify"]
    assert send_json("POST", "/passkeys/options")["verify"]
    sign_in
    send_json("DELETE", path)
    assert_equal ["two"], posts
  end

  def test_sessions_end
    register
    @clock += Vault::SESSION_LIFE + 1
    send_json("POST", "/posts", { text: "late" })
    assert_equal 401, status
    sign_in
    cookies = rack_mock_session.cookie_jar.to_hash
    send_json("DELETE", "/session")
    cookies.each { |name, value| set_cookie("#{name}=#{value}; secure", URI(ORIGIN)) }
    send_json("POST", "/posts", { text: "stolen cookie" })
    assert_equal 401, status
  end

  def test_reset_locks_out_a_lost_device
    register
    code = FeedServer.vault.reset
    send_json("POST", "/posts", { text: "thief" })
    assert_equal 401, status
    sign_in
    assert_equal 401, status
    register(WebAuthn::FakeClient.new(ORIGIN), code:)
    assert_equal 200, status
  end

  # ---- Bad input ----

  def test_bad_input_is_explained
    register
    [[{ text: "" }, 422], [{ text: " \n" }, 422], [{ text: 5 }, 422], [{}, 422], [[1], 400], ["{", 400],
     [{ text: "x" * 10_001 }, 422], [{ text: "x" * 70_000 }, 413], [{ text: "x", reply_to: "nope" }, 422],
     [{ text: "x", reply_to: ["a"] }, 422]].each do |data, expected|
      send_json("POST", "/posts", data)
      assert_equal expected, status, data.inspect[0, 60]
      assert reply["error"]
    end
    send_json("DELETE", "/posts/tag:example.net,2020-01-01:000000Z")
    assert_equal 404, status
    capture_io { send_json("POST", "/session", { credential: nil }) }
    assert_operator status, :<, 500
    assert_empty posts
  end

  def test_posting_is_rate_limited
    register
    FeedServer.feed.change("example.net") { |feed| 60.times { |i| feed.add("p#{i}") } }
    send_json("POST", "/posts", { text: "one more" })
    assert_equal 429, status
  end
end
