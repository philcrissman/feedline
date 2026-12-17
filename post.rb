#!/usr/bin/env ruby
# frozen_string_literal: true

# Posts to a social feed: an RSS file you can host anywhere.
#
#   post.rb init                      create an empty feed (refuses to overwrite one)
#   post.rb "Hello, web."             add a post
#   post.rb reply TAG "Agreed."       reply to the post with this ID
#   post.rb list                      show your posts and their IDs
#   post.rb delete TAG                remove a post
#   post.rb publish                   publish again, if it failed the first time
#
# With no text, the post is read from standard input.
#
# Settings (environment variables):
#   FEED_HANDLE   your domain, e.g. example.net       (required)
#   FEED_FILE     where the feed is on this machine   (default: social.xml)
#   FEED_NAME     your name, used by init             (default: your handle)
#   FEED_PULL     command that fetches the latest feed, run before a change
#   FEED_PUBLISH  command that puts the feed online, run after a change
#
# Both commands run in the folder that holds FEED_FILE. The README has examples.

require "cgi"
require "rexml/document"
require "time"

class Failure < StandardError; end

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
    return warn("FEED_PUBLISH isn't set, so this is only on your machine, at #{@path}.") unless @publish

    run(@publish) or raise Failure, "Saved to #{@path}, but FEED_PUBLISH failed. " \
                                    "Once that's fixed, run `publish`. Don't post it again."
  end

  private

  def run(command)
    command.nil? || system(command, chdir: File.dirname(@path), out: :err)
  end
end

# The RSS document itself. Knows nothing about where it's stored.
class Feed
  THREADING = "http://purl.org/syndication/thread/1.0"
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
    text = text.strip
    raise Failure, "There's nothing to post." if text.empty?
    raise Failure, "#{reply_to.inspect} isn't a post ID (tag:domain,date:time)." if reply_to && !reply_to.match?(TAG)

    time = first_free_second(now.utc)
    item = REXML::Element.new("item")
    child(item, "guid", "isPermaLink" => "false").text = tag(time)
    child(item, "pubDate").text = time.httpdate
    child(item, "description").text = to_html(text)
    if reply_to
      @doc.root.add_namespace("thr", THREADING)
      child(item, "thr:in-reply-to", "ref" => reply_to)
    end
    item.add(REXML::Text.new("\n    ", true))
    insert_first(item)
    tag(time)
  end

  def delete(guid)
    item = items.find { |i| i.elements["guid"]&.text == guid }
    raise Failure, "No post with the ID #{guid}." unless item

    gap = item.previous_sibling_node
    gap.remove if gap.is_a?(REXML::Text) && gap.value.strip.empty?
    item.remove
  end

  def list
    items.map do |item|
      html = item.elements["description"]&.text.to_s
      [item.elements["guid"]&.text, CGI.unescapeHTML(html.gsub(/<br>\s*/, " "))]
    end
  end

  # Written without reformatting, so existing posts are left exactly as they were.
  def to_s = "#{@doc.to_s.chomp}\n"

  private

  def items = @channel.get_elements("item")
  def tag(time) = "tag:#{@handle},#{time.strftime('%Y-%m-%d:%H%M%SZ')}"

  def child(item, name, attributes = {})
    item.add(REXML::Text.new("\n      ", true))
    item.add_element(name, attributes)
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

  # An RSS description is HTML, so plain text has to be escaped to survive.
  def to_html(text) = CGI.escapeHTML(text).gsub(/\r?\n/, "<br>")
end

def optional(name)
  value = ENV[name].to_s.strip
  value unless value.empty?
end

def setting(name, default = nil)
  optional(name) || default or raise Failure, "Set #{name} first. The top of this file lists the settings."
end

def main(args)
  return puts(File.read(__FILE__)[/^# Posts.*?(?=\n\n)/m].gsub(/^# ?/, "")) if %w[-h --help].include?(args.first)

  handle = setting("FEED_HANDLE").downcase
  local = LocalFeed.new(setting("FEED_FILE", "social.xml"),
                        pull: optional("FEED_PULL"), publish: optional("FEED_PUBLISH"))

  if args == ["init"]
    local.create(Feed.blank(handle, setting("FEED_NAME", handle)).to_s)
    return puts("Created an empty feed for #{handle}.")
  end
  if args == ["publish"]
    local.publish
    return puts(optional("FEED_PUBLISH") ? "Published." : "Nothing published.")
  end

  command = %w[list delete reply].include?(args.first) ? args.shift : "post"
  target = args.shift if %w[delete reply].include?(command)
  raise Failure, "Which post? Give its ID." if target.nil? && %w[delete reply].include?(command)
  raise Failure, "Put quotes around the post." if args.size > 1

  text = args.first || $stdin.read if %w[post reply].include?(command)
  local.pull unless command == "list"
  feed = Feed.new(local.read, handle)

  case command
  when "list" then return feed.list.each { |guid, body| puts "#{guid}\n  #{body}" }
  when "delete"
    feed.delete(target)
    done = "Deleted #{target}"
  else
    done = "Posted #{feed.add(text, reply_to: target)}"
  end
  local.write(feed.to_s)
  local.publish
  puts done
end

if $PROGRAM_NAME == __FILE__
  begin
    main(ARGV.dup)
  rescue Failure => e
    abort e.message
  end
end
