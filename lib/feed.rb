# frozen_string_literal: true

# The feed itself, shared by post.rb and server.rb.

require "cgi"
require "rexml/document"
require "time"

class Failure < StandardError; end
class NotPublished < Failure; end
class NotFound < Failure; end

# The feed on this machine, and the commands that keep it in step with the web.
class LocalFeed
  def initialize(path, pull: nil, publish: nil)
    @path = File.expand_path(path)
    @pull = pull
    @publish = publish
  end

  def create(xml)
    raise Failure, "#{@path} already exists. Nothing was changed." if File.exist?(@path)

    write(xml)
  end

  def exist? = File.exist?(@path)

  # One change at a time, from fetching the latest feed to saving the new one.
  # Give it a block that changes the feed. Publishing is a separate step, because
  # a post that's saved but not online yet is a different problem from a lost one.
  def change(handle)
    locked do
      pull
      feed = Feed.new(read, handle)
      result = yield feed
      write(feed.to_s)
      result
    end
  end

  def read
    File.read(@path, encoding: "UTF-8")
  rescue Errno::ENOENT
    raise Failure, "There's no feed at #{@path} yet. Run `init` first."
  end

  # Writes a new file and swaps it in, so a crash can't leave half a feed.
  def write(xml)
    File.write("#{@path}.new", xml)
    File.rename("#{@path}.new", @path)
  rescue SystemCallError => e
    raise Failure, "Couldn't save the feed: #{e.message}"
  end

  def pull
    run(@pull) or raise Failure, "FEED_PULL failed, so nothing was changed."
  end

  def publish
    locked { run(@publish) } or raise NotPublished, "Saved to #{@path}, but FEED_PUBLISH failed. " \
                                                    "Once that's fixed, run `publish`. Don't post it again."
  end

  def publishes? = !@publish.nil?

  private

  def locked
    File.open("#{@path}.lock", File::RDWR | File::CREAT) do |file|
      file.flock(File::LOCK_EX)
      yield
    end
  end

  def run(command)
    command.nil? || system(command, chdir: File.dirname(@path), out: :err)
  end
end

# The RSS document itself. Knows nothing about where it's stored.
class Feed
  THREADING = "http://purl.org/syndication/thread/1.0"
  ATOM = "http://www.w3.org/2005/Atom"
  TAG = /\Atag:[a-z0-9.-]+,\d{4}-\d{2}-\d{2}:\S+\z/

  def self.blank(handle, name)
    new(<<~XML, handle)
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0" xmlns:thr="#{THREADING}">
        <channel>
          <title>#{CGI.escapeHTML(name)}</title>
          <link>https://#{handle}/</link>
          <description>Posts by #{CGI.escapeHTML(name)}</description>
          <ttl>15</ttl>
        </channel>
      </rss>
    XML
  end

  def initialize(xml, handle)
    @doc = REXML::Document.new(xml)
    @handle = handle
    @channel = @doc.elements["rss/channel"] or raise Failure, "That file isn't an RSS feed."
  rescue REXML::ParseException => e
    raise Failure, "The feed isn't valid XML: #{e.message.lines.first.strip}"
  end

  def add(text, reply_to: nil, now: Time.now)
    text = clean(text)
    raise Failure, "#{reply_to.inspect} isn't a post ID (tag:domain,date:time)." if reply_to && !reply_to.match?(TAG)

    time = first_free_second(now.utc)
    item = REXML::Element.new("item")
    child(item, "guid", { "isPermaLink" => "false" }).text = tag(time)
    child(item, "pubDate").text = time.httpdate
    child(item, "description").text = to_html(text)
    if reply_to
      @doc.root.add_namespace("thr", THREADING)
      child(item, "thr:in-reply-to", { "ref" => reply_to })
    end
    item.add(REXML::Text.new("\n    ", true))
    insert_first(item)
    tag(time)
  end

  # The ID and the date stay the same, so replies still point at the right post.
  def edit(guid, text, now: Time.now)
    text = clean(text)

    item = find(guid)
    return if text_of(item) == text

    item.elements["description"].text = to_html(text)
    @doc.root.add_namespace("atom", ATOM)
    updated = item.elements["atom:updated"] || child(item, "atom:updated", after: "description")
    updated.text = now.utc.iso8601
  end

  def delete(guid)
    item = find(guid)
    gap = item.previous_sibling_node
    gap.remove if gap.is_a?(REXML::Text) && gap.value.strip.empty?
    item.remove
  end

  def text(guid) = text_of(find(guid))

  # How many posts were added since a given time.
  def count_since(time)
    items.count { |item| Time.httpdate(item.elements["pubDate"].text) >= time rescue false }
  end

  def list = items.map { |item| [item.elements["guid"]&.text, text_of(item)] }

  # Written without reformatting, so existing posts are left exactly as they were.
  def to_s = "#{@doc.to_s.chomp}\n"

  private

  def items = @channel.get_elements("item")
  def tag(time) = "tag:#{@handle},#{time.strftime('%Y-%m-%d:%H%M%SZ')}"

  def find(guid)
    items.find { |i| i.elements["guid"]&.text == guid } or raise NotFound, "No post with the ID #{guid}."
  end

  # Adds an element on its own line: at the end of the item, or after a sibling.
  def child(item, name, attributes = {}, after: nil)
    gap = REXML::Text.new("\n      ", true)
    element = REXML::Element.new(name)
    element.add_attributes(attributes)
    if after
      item.insert_after(item.elements[after], gap)
      item.insert_after(gap, element)
    else
      item.add(gap)
      item.add(element)
    end
    element
  end

  def insert_first(item)
    if (newest = items.first)
      @channel.insert_before(newest, item)
      @channel.insert_before(newest, REXML::Text.new("\n    ", true))
    else
      last = @channel.children.last
      last.remove if last.is_a?(REXML::Text) && last.value.strip.empty?
      @channel.add(REXML::Text.new("\n    ", true))
      @channel.add(item)
      @channel.add(REXML::Text.new("\n  ", true))
    end
  end

  # IDs are only as fine as a second, so a second post in the same one moves along.
  def first_free_second(time)
    taken = items.map { |i| i.elements["guid"]&.text }
    time += 1 while taken.include?(tag(time))
    time
  end

  # XML doesn't allow most control characters. One would make the whole feed unreadable.
  def clean(text)
    text = text.encode("UTF-8").scrub("").delete("\u0000-\u0008\u000B\u000C\u000E-\u001F\uFFFE\uFFFF").strip
    raise Failure, "There's nothing to post." if text.empty?

    text
  end

  # An RSS description is HTML, so plain text has to be escaped to survive.
  def to_html(text) = CGI.escapeHTML(text).gsub(/\r?\n/, "<br>")
  def text_of(item) = CGI.unescapeHTML(item.elements["description"]&.text.to_s.gsub(/<br\s*\/?>/, "\n"))
end

# Settings come from environment variables. post.rb lists them.
module Settings
  module_function

  def optional(name)
    value = ENV[name].to_s.strip
    value unless value.empty?
  end

  def setting(name, default = nil)
    optional(name) || default or raise Failure, "Set #{name} first. The README lists the settings."
  end

  def handle = setting("FEED_HANDLE").downcase
  def name = setting("FEED_NAME", handle)

  def local_feed
    LocalFeed.new(setting("FEED_FILE", "social.xml"),
                  pull: optional("FEED_PULL"), publish: optional("FEED_PUBLISH"))
  end
end
