# frozen_string_literal: true

require "minitest/autorun"
require "openssl"
require "stringio"
require "zlib"
require_relative "../lib/fetcher"

class FetcherTest < Minitest::Test
  # A small HTTPS site on this machine. Give it a block that answers a request.
  class Site
    attr_reader :port, :certificate, :requests

    def initialize(&answer)
      key = OpenSSL::PKey::RSA.new(2048)
      @certificate = OpenSSL::X509::Certificate.new.tap do |cert|
        cert.version = 2
        cert.serial = 1
        cert.subject = cert.issuer = OpenSSL::X509::Name.parse("/CN=site.example")
        cert.public_key = key.public_key
        cert.not_before = Time.now - 60
        cert.not_after = Time.now + 3600
        extensions = OpenSSL::X509::ExtensionFactory.new(cert, cert)
        cert.add_extension(extensions.create_extension("basicConstraints", "CA:TRUE", true))
        cert.add_extension(extensions.create_extension("subjectAltName", "DNS:site.example", false))
        cert.sign(key, OpenSSL::Digest.new("SHA256"))
      end
      context = OpenSSL::SSL::SSLContext.new
      context.cert = @certificate
      context.key = key
      plain = TCPServer.new("127.0.0.1", 0)
      @port = plain.addr[1]
      @requests = []
      @server = OpenSSL::SSL::SSLServer.new(plain, context)
      @thread = Thread.new { loop { serve(answer) } }
      @thread.report_on_exception = false
    end

    def serve(answer)
      socket = @server.accept
      Thread.new do
        request = +""
        while (line = socket.gets) && line != "\r\n" do request << line end
        @requests << request
        answer.call(socket, request[/\AGET (\S+)/, 1], request)
      rescue SystemCallError, OpenSSL::SSL::SSLError, IOError
        nil
      ensure
        socket.close
      end
    rescue OpenSSL::SSL::SSLError, SystemCallError
      nil
    end

    def close = (@thread.kill; @server.close)
  end

  # Finds every name on this machine, but still refuses the ones marked private.
  class LocalFetcher < Fetcher
    attr_accessor :site, :clock

    private

    def now = super + clock.to_i
    def addresses(host) = host == "private.example" ? ["10.0.0.5"] : ["127.0.0.1"]
    def allowed?(ip) = ip == "127.0.0.1" || super
    def ports = [443, site.port]

    def secure(http)
      super
      http.cert_store = OpenSSL::X509::Store.new.tap { |store| store.add_cert(site.certificate) }
    end
  end

  def with_site(answer)
    @site = Site.new(&answer)
    @fetcher = LocalFetcher.new(agent: "Test (+https://me.example/)")
    @fetcher.site = @site
    yield
  ensure
    @site.close
  end

  def url(path = "/", host: "site.example") = "https://#{host}:#{@site.port}#{path}"

  def respond(socket, body, status: "200 OK", **headers)
    socket.write("HTTP/1.1 #{status}\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n" \
                 "#{headers.map { |name, value| "#{name.to_s.tr("_", "-")}: #{value}\r\n" }.join}\r\n#{body}")
  end

  def assert_refused(pattern, address, ...)
    error = assert_raises(Fetcher::Failed, address) { @fetcher.get(address, ...) }
    assert_match(pattern, error.message)
  end

  def test_which_addresses_are_public
    %w[8.8.8.8 1.1.1.1 172.15.0.1 172.32.0.1 2606:4700::1111 2a00:1450:4001::1].each { |ip| assert Fetcher.public?(ip), ip }
    %w[127.0.0.1 10.1.2.3 172.16.0.1 172.31.255.255 192.168.1.1 169.254.169.254 100.64.0.1 0.0.0.0 224.0.0.1
       255.255.255.255 ::1 :: fe80::1 fc00::1 fdaa:0:1::3 ::ffff:127.0.0.1 ::ffff:8.8.8.8 64:ff9b::a00:1 2002:7f00:1::
       2001:db8::1 2001:0:1::1 ff02::1 nonsense].each { |ip| refute Fetcher.public?(ip), ip }
  end

  def test_the_real_thing_refuses_private_addresses
    fetcher = Fetcher.new(agent: "Test")
    %w[https://127.0.0.1/ https://localhost/ https://169.254.169.254/latest/meta-data https://[::1]/ https://0x7f000001/
       https://2130706433/ https://127.1/ https://[::ffff:10.0.0.1]/].each do |address|
      assert_raises(Fetcher::Failed, address) { fetcher.get(address) }
    end
  end

  def test_only_plain_https_addresses
    with_site(->(socket, *) { respond(socket, "no") }) do
      ["http://site.example/", "file:///etc/passwd", "gopher://site.example/", "https://site.example:22/", "https:///x",
       "https://user:pass@site.example/", "", "not a url", "https://a b/"].each { |address| assert_refused(/address/, address) }
      assert_empty @site.requests
    end
  end

  def test_reads_a_page_and_says_who_is_asking
    with_site(->(socket, *) { respond(socket, "<rss/>") }) do
      page = @fetcher.get(url("/feed?a=1"))
      assert_equal ["<rss/>", url("/feed?a=1")], [page.text, page.url]
      assert_match(%r{GET /feed\?a=1 .*User-Agent: Test \(\+https://me.example/\)}m, @site.requests.first)
      refute_match(/cookie|authorization/i, @site.requests.first)
    end
  end

  def test_redirects_are_followed_but_checked_each_time
    answer = lambda do |socket, path, _|
      to = { "/a" => "/b", "/in" => "https://private.example/", "/http" => "http://site.example/", "/file" => "file:///etc/passwd",
             "/loop" => "/loop", "/none" => "" }[path]
      to ? respond(socket, "", status: "302 Found", Location: to) : respond(socket, "arrived")
    end
    with_site(answer) do
      page = @fetcher.get(url("/a"))
      assert_equal ["arrived", url("/b")], [page.text, page.url]
      assert_refused(/public internet/, url("/in"))
      assert_refused(/https addresses/, url("/http"))
      assert_refused(/https addresses/, url("/file"))
      assert_refused(/kept redirecting/, url("/loop"))
    end
  end

  def test_huge_pages_are_dropped
    bomb = Zlib.gzip("a" * 50_000_000)
    answer = lambda do |socket, path, _|
      next respond(socket, bomb, Content_Encoding: "gzip") if path == "/bomb"

      socket.write("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n")
      100_000.times { socket.write("x" * 10_000) }
    end
    with_site(answer) do
      assert_refused(/too big/, url("/endless"))
      assert_refused(/too big/, url("/bomb"))
    end
  end

  def test_slow_sites_are_given_up_on
    with_site(->(socket, *) { socket.write("HTTP/1.1 200 OK\r\n\r\n"); 100.times { socket.write("x"); sleep 0.1 } }) do
      limit = Fetcher::TIME_LIMIT
      Fetcher.send(:remove_const, :TIME_LIMIT)
      Fetcher.const_set(:TIME_LIMIT, 0.5)
      assert_refused(/too long/, url)
    ensure
      Fetcher.send(:remove_const, :TIME_LIMIT)
      Fetcher.const_set(:TIME_LIMIT, limit)
    end
  end

  def test_broken_sites_are_explained
    answer = lambda do |socket, path, _|
      path == "/404" ? respond(socket, "", status: "404 Not Found") : socket.write(path == "/junk" ? "hello\r\n\r\n" : "")
    end
    with_site(answer) do
      assert_refused(/error \(404\)/, url("/404"))
      assert_refused(/answer properly/, url("/junk"))
      assert_refused(/answer properly/, url("/silent"))
      assert_refused(/certificate/, url(host: "other.example"))
    end
  end

  def test_asks_again_politely
    answer = lambda do |socket, _, request|
      next respond(socket, "", status: "304 Not Modified") if request.include?('If-None-Match: "v1"')

      respond(socket, "first", ETag: '"v1"')
    end
    with_site(answer) do
      2.times { assert_equal "first", @fetcher.get(url).text }
      assert_equal 1, @site.requests.size
      @fetcher.clock = Fetcher::FRESH + 1
      assert_equal "first", @fetcher.get(url).text
      assert_equal "first", @fetcher.get(url, fresh: true).text
      assert_equal 3, @site.requests.size
    end
  end

  def test_old_encodings
    answer = lambda do |socket, path, _|
      case path
      when "/header" then respond(socket, "caf\xE9".b, Content_Type: "text/xml; charset=ISO-8859-1")
      when "/xml" then respond(socket, "<?xml version='1.0' encoding='windows-1252'?>\x93hi\x94".b)
      when "/bad" then respond(socket, "caf\xE9".b, Content_Type: "text/xml; charset=nonsense")
      else respond(socket, "\xEF\xBB\xBFcafé".b)
      end
    end
    with_site(answer) do
      assert_equal "café", @fetcher.get(url("/header")).text
      assert_includes @fetcher.get(url("/xml")).text, "“hi”"
      assert_equal "café", @fetcher.get(url("/utf8")).text
      assert @fetcher.get(url("/bad")).text.valid_encoding?
    end
  end
end
