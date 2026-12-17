# frozen_string_literal: true

# The feed itself, shared by post.rb and server.rb.

require "cgi"
require "fileutils"
require "rexml/document"
require "time"
require_relative "safe_file"

class Failure < StandardError; end
class NotPublished < Failure; end
class NotFound < Failure; end

# The feed's files on this machine, and the commands that keep them in step with the web.
#
# The newest posts are in the main file, such as social.xml. Every post is also in a
# file for its month, such as social-2026-12.xml. posts.rb decides what goes where.
class LocalFeed
  MONTH = /\A\d{4}-(?:0[1-9]|1[0-2])\z/

  def initialize(path, pull: nil, publish: nil)
    @path = File.expand_path(path)
    @pull = pull
    @publish = publish
  end

  def create(xml)
    raise Failure, "#{@path} already exists. Nothing was changed." if File.exist?(@path)

    not_published_yet
    write(xml)
  end

  def exist? = File.exist?(@path)

  # What a file is called: the main one, or a month's.
  def name(month = nil)
    base = File.basename(@path)
    month ? base.sub(/(\.[^.]*)?\z/) { "-#{month}#{$1}" } : base
  end

  # The months that have a file, oldest first.
  def months
    Dir.children(File.dirname(@path)).filter_map { |file| file[/\d{4}-\d{2}/] if file =~ /\d{4}-\d{2}/ && file == name($&) }.sort
  end

  # One change at a time, from fetching the latest posts to saving the new ones.
  # Give it a block that changes them. Publishing is a separate step, because a post
  # that's saved but not online yet is a different problem from a lost one.
  def change(handle)
    locked do
      pull
      posts = Posts.new(self, handle)
      result = yield posts
      not_published_yet
      posts.save
      result
    end
  end

  def read(month = nil)
    File.read(file(month), encoding: "UTF-8")
  rescue Errno::ENOENT
    raise NotFound, "There are no posts from #{month}." if month

    raise Failure, "There's no feed at #{@path} yet. Run `init` first."
  end

  def write(xml, month = nil)
    SafeFile.write(file(month), xml)
  rescue SystemCallError => e
    raise Failure, "Couldn't save the feed: #{e.message}"
  end

  # Skipped while there are changes that haven't been published, because fetching the
  # feed would replace them with the older copy that's online.
  def pull
    return if File.exist?(unpublished)

    run(@pull) or raise Failure, "FEED_PULL failed, so nothing was changed."
  end

  def publish
    locked { run(@publish) && FileUtils.rm_f(unpublished) } or raise NotPublished, "Saved to #{@path}, but FEED_PUBLISH failed. " \
                                                    "Once that's fixed, run `publish`. Don't post it again."
  end

  def publishes? = !@publish.nil?

  private

  def unpublished = "#{@path}.unpublished"
  def not_published_yet = (FileUtils.touch(unpublished) if publishes?)
  def file(month) = File.join(File.dirname(@path), name(month))
  def locked(&) = SafeFile.lock(@path, &)

  def run(command)
    command.nil? || system(command, chdir: File.dirname(@path), out: :err)
  end
end

# One RSS document. Knows nothing about where it's stored, or about other files.
class Feed
  THREADING = "http://purl.org/syndication/thread/1.0"
  ATOM = "http://www.w3.org/2005/Atom"
  HISTORY = "http://purl.org/syndication/history/1.0"
  TAG = /\Atag:[a-z0-9.-]+,\d{4}-\d{2}-\d{2}:\S+\z/

  attr_reader :handle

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
    insert(item, before: items.first)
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
    remove(find(guid))
  end

  def text(guid) = text_of(find(guid))
  def ids = items.map { |item| id_of(item) }
  def include?(guid) = ids.include?(guid)

  # The month a post belongs to, such as "2026-12". IDs say so themselves.
  def month(guid)
    guid[/\Atag:#{Regexp.escape(@handle)},(\d{4}-\d{2})-/, 1] || time_of(find(guid))&.strftime("%Y-%m")
  end

  # Copies a post from another file, into its place by date.
  def copy(guid, from:)
    item = from.item(guid)
    from.namespaces.each { |prefix, uri| @doc.root.add_namespace(prefix, uri) unless @doc.root.namespace(prefix) }
    time = time_of(item)
    insert(item.deep_clone, before: items.find { |other| time && (theirs = time_of(other)) && theirs <= time })
  end

  # The same feed without any posts, to start a month's file with.
  def blank_archive
    archive = Feed.new(to_s, @handle)
    archive.ids.each { |guid| archive.delete(guid) }
    %w[archives prev-archive].each { |rel| archive.link(rel, nil) }
    archive.mark_as_archive
    archive
  end

  # Links to another file, or removes the link if there's nothing to point to.
  def link(rel, href)
    link = find_link(rel)
    if href.nil?
      remove(link) if link
    elsif link
      link.add_attribute("href", href)
    else
      @doc.root.add_namespace("atom", ATOM)
      add_to_channel("atom:link", { "rel" => rel, "href" => href })
    end
  end

  def linked(rel) = find_link(rel)&.attributes&.[]("href")

  # How many posts were added since a given time.
  def count_since(time)
    items.count { |item| (posted = time_of(item)) && posted >= time }
  end

  def list = items.map { |item| [id_of(item), text_of(item)] }

  # Written without reformatting, so existing posts are left exactly as they were.
  def to_s = "#{@doc.to_s.chomp}\n"

  protected

  def item(guid) = find(guid)
  def namespaces = @doc.root.namespaces.reject { |prefix, _| prefix == "xmlns" }

  # Tells feed readers this file is history, so they don't need to keep checking it.
  def mark_as_archive
    @doc.root.add_namespace("fh", HISTORY)
    add_to_channel("fh:archive")
  end

  private

  # Plain loops, because REXML's own lookups are far too slow for a few hundred posts.
  def items = @channel.children.select { |child| child.is_a?(REXML::Element) && child.expanded_name == "item" }
  def field(item, name) = item.children.find { |child| child.is_a?(REXML::Element) && child.expanded_name == name }
  def id_of(item) = field(item, "guid")&.text

  def time_of(item)
    Time.httpdate(field(item, "pubDate").text).utc
  rescue ArgumentError, NoMethodError
    nil
  end

  def find_link(rel)
    @channel.elements.find { |e| e.name == "link" && e.namespace == ATOM && e.attributes["rel"] == rel }
  end

  # Takes out an element, and the space that set it on its own line.
  def remove(element)
    gap = element.previous_sibling_node
    gap.remove if gap.is_a?(REXML::Text) && gap.value.strip.empty?
    element.remove
  end

  # Adds an element after the feed's own details, before any posts.
  def add_to_channel(name, attributes = {})
    element = REXML::Element.new(name)
    element.add_attributes(attributes)
    insert(element, before: items.first)
  end

  def tag(time) = "tag:#{@handle},#{time.strftime('%Y-%m-%d:%H%M%SZ')}"

  def find(guid)
    items.find { |item| id_of(item) == guid } or raise NotFound, "No post with the ID #{guid}."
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

  def insert(element, before:)
    if before
      @channel.insert_before(before, element)
      @channel.insert_before(before, REXML::Text.new("\n    ", true))
    else
      last = @channel.children.last
      last.remove if last.is_a?(REXML::Text) && last.value.strip.empty?
      @channel.add(REXML::Text.new("\n    ", true))
      @channel.add(element)
      @channel.add(REXML::Text.new("\n  ", true))
    end
  end

  # IDs are only as fine as a second, so a second post in the same one moves along.
  def first_free_second(time)
    taken = ids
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
  def text_of(item) = CGI.unescapeHTML(field(item, "description")&.text.to_s.gsub(/<br\s*\/?>/, "\n"))
end

require_relative "posts"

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
