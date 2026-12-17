# frozen_string_literal: true

require "ipaddr"
require "net/http"
require "socket"
require "timeout"
require "uri"

# Fetches other people's feeds for the timeline page. Browsers won't let a page read most
# ordinary feeds, but a server can.
#
# It's only for whoever runs this server, and it treats every address as hostile, because
# they come from strangers' pages. It only speaks HTTPS, to the public internet: otherwise
# a feed address could be used to reach private machines near this one.
class Fetcher
  class Failed < StandardError; end

  Page = Struct.new(:url, :text, :etag, :modified, :checked)

  MAX_BYTES = 2_000_000
  MAX_REDIRECTS = 5
  TIME_LIMIT = 15
  AT_ONCE = 8
  FRESH = 5 * 60
  CACHE_BYTES = 20_000_000

  # Everything that isn't the public internet.
  PRIVATE = %w[0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.0.0.0/24 192.0.2.0/24
               192.88.99.0/24 192.168.0.0/16 198.18.0.0/15 198.51.100.0/24 203.0.113.0/24 224.0.0.0/4 240.0.0.0/4
               2001::/23 2001:db8::/32 2002::/16].map { |range| IPAddr.new(range) }.freeze
  PUBLIC_IPV6 = IPAddr.new("2000::/3")

  def self.public?(address)
    ip = IPAddr.new(address)
    (ip.ipv4? || PUBLIC_IPV6.include?(ip)) && PRIVATE.none? { |range| range.family == ip.family && range.include?(ip) }
  rescue IPAddr::Error
    false
  end

  def initialize(agent:)
    @agent = agent
    @cache = {}
    @lock = Mutex.new
    @busy = 0
  end

  # Returns a Page. Asks the site again only after a few minutes, unless fresh is true.
  def get(url, fresh: false)
    known = @lock.synchronize { @cache[url] }
    return known if known && !fresh && now - known.checked < FRESH

    take_turn { remember(url, Timeout.timeout(TIME_LIMIT, Failed, "Took too long to answer.") { follow(url, known) }) }
  end

  private

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def take_turn
    @lock.synchronize do
      raise Failed, "Too many feeds at once. Try again in a moment." if @busy >= AT_ONCE

      @busy += 1
    end
    begin
      yield
    ensure
      @lock.synchronize { @busy -= 1 }
    end
  end

  def remember(url, page)
    @lock.synchronize do
      @cache.delete(url)
      @cache[url] = page
      size = @cache.sum { |_, kept| kept.text.bytesize }
      size -= @cache.shift.last.text.bytesize while size > CACHE_BYTES
    end
    page
  end

  def follow(url, known)
    address = url
    (MAX_REDIRECTS + 1).times do
      uri = check(address)
      response, body = request(uri, known)
      case response
      when Net::HTTPNotModified
        raise Failed, "The site gave a confusing answer." unless known

        return known.dup.tap { |page| page.checked = now }
      when Net::HTTPSuccess
        return Page.new(uri.to_s, to_utf8(body, response), response["ETag"], response["Last-Modified"], now)
      when Net::HTTPRedirection
        address = URI.join(uri.to_s, response["Location"].to_s).to_s
      else
        raise Failed, "The site answered with an error (#{response.code})."
      end
    end
    raise Failed, "The site kept redirecting."
  rescue URI::Error
    raise Failed, "That isn't an address this can read."
  end

  def check(address)
    uri = URI.parse(address)
    return uri if uri.is_a?(URI::HTTPS) && !uri.hostname.to_s.empty? && uri.userinfo.nil? && ports.include?(uri.port)

    raise Failed, "Only ordinary https addresses can be read."
  end

  # Connects to the address that was checked, not to the name, which could have changed
  # its answer in between.
  def request(uri, known)
    allowed = addresses(uri.hostname).select { |ip| allowed?(ip) }
    raise Failed, "That address isn't on the public internet." if allowed.empty?

    allowed.first(3).each_with_index do |ip, i|
      return exchange(uri, ip, known)
    rescue SystemCallError, Net::OpenTimeout
      raise Failed, "Couldn't connect to the site." if i == [allowed.size, 3].min - 1
    end
  rescue SocketError
    raise Failed, "There's no site at that address."
  rescue OpenSSL::SSL::SSLError
    raise Failed, "The site's HTTPS certificate isn't valid."
  rescue Net::ReadTimeout, Net::ProtocolError, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Zlib::Error, IOError
    raise Failed, "The site didn't answer properly."
  end

  def exchange(uri, ip, known)
    http = Net::HTTP.new(uri.hostname, uri.port, nil)
    http.ipaddr = ip
    http.use_ssl = true
    http.open_timeout = 5
    http.read_timeout = 10
    http.max_retries = 0
    secure(http)

    ask = Net::HTTP::Get.new(uri.request_uri)
    ask["User-Agent"] = @agent
    ask["Accept"] = "application/rss+xml, application/atom+xml, application/xml;q=0.9, text/html;q=0.8, */*;q=0.5"
    ask["If-None-Match"] = known.etag if known&.etag
    ask["If-Modified-Since"] = known.modified if known&.modified

    http.start do
      body = +"".b
      response = http.request(ask) do |answer|
        next unless answer.is_a?(Net::HTTPSuccess)

        answer.read_body do |chunk|
          body << chunk
          raise Failed, "That's too big to be a feed." if body.bytesize > MAX_BYTES
        end
      end
      return [response, body]
    end
  end

  # Says what encoding it's in, in the header or the XML itself. Most are UTF-8.
  def to_utf8(body, response)
    name = response.type_params["charset"] || body[0, 200][/\A\s*(?:\xEF\xBB\xBF)?<\?xml[^>]*encoding=["']([\w.-]+)["']/n, 1] || "UTF-8"
    encoding = Encoding.find(name.delete(%("'))) rescue Encoding::UTF_8
    encoding = Encoding::UTF_8 if encoding.dummy?
    body.force_encoding(encoding).encode("UTF-8", invalid: :replace, undef: :replace).scrub.delete_prefix("\uFEFF")
  end

  # Separate, so the tests can stand in for the internet.
  def addresses(host) = Addrinfo.getaddrinfo(host, nil, nil, :STREAM).map(&:ip_address).uniq
  def allowed?(ip) = Fetcher.public?(ip)
  def ports = [443]
  def secure(http) = http.verify_mode = OpenSSL::SSL::VERIFY_PEER
end
