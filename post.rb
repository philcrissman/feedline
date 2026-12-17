#!/usr/bin/env ruby
# frozen_string_literal: true

# Posts to a social feed: an RSS file in an S3 bucket.
#
#   post.rb init                      create an empty feed (refuses to overwrite one)
#   post.rb "Hello, web."             add a post
#   post.rb reply TAG "Agreed."       reply to the post with this ID
#   post.rb list                      show your posts and their IDs
#   post.rb delete TAG                remove a post
#
# With no text, the post is read from standard input.
#
# Settings (environment variables):
#   FEED_HANDLE  your domain, e.g. example.net        (required)
#   FEED_BUCKET  the S3 bucket                        (or use FEED_FILE)
#   FEED_KEY     the file's path in the bucket        (default: social.xml)
#   FEED_FILE    write to a local file instead of S3, to try things out
#   FEED_NAME    your name, used by init              (default: your handle)
#
# Uses the `aws` command line tool, with whatever credentials it already has.

require "cgi"
require "json"
require "open3"
require "rexml/document"
require "tempfile"
require "time"

class Failure < StandardError; end

# The feed in S3. Every save says which version it was based on, so posting
# from two machines at once fails loudly instead of losing a post.
class S3Store
  def initialize(bucket, key)
    @bucket = bucket
    @key = key
  end

  def read
    Tempfile.create("feed") do |file|
      out = aws("get-object", file.path)
      @etag = JSON.parse(out).fetch("ETag")
      File.read(file.path, encoding: "UTF-8")
    end
  end

  def create(xml) = put(xml, "--if-none-match", "*")
  def update(xml) = put(xml, "--if-match", @etag)

  private

  def put(xml, *condition)
    Tempfile.create("feed") do |file|
      file.write(xml)
      file.close
      aws("put-object", "--body", file.path,
          "--content-type", "application/rss+xml; charset=utf-8",
          "--cache-control", "public, max-age=60", *condition)
    end
  end

  def aws(command, *args)
    out, err, status = Open3.capture3(
      "aws", "s3api", command, "--bucket", @bucket, "--key", @key, "--output", "json", *args
    )
    return out if status.success?

    raise Failure, explain(err)
  rescue Errno::ENOENT
    raise Failure, "Can't find the `aws` command. Install the AWS CLI first."
  end

  def explain(err)
    case err
    when /NoSuchKey/ then "There's no feed at s3://#{@bucket}/#{@key} yet. Run `init` first."
    when /PreconditionFailed|ConditionalRequestConflict/
      "The feed already exists, or changed while you were posting. Nothing was saved."
    when /Unknown options.*--if-/m then "Your AWS CLI is too old to save safely. Please update it."
    else "AWS said: #{err.strip}"
    end
  end
end

class FileStore
  def initialize(path) = @path = path

  def read
    File.read(@path, encoding: "UTF-8")
  rescue Errno::ENOENT
    raise Failure, "There's no feed at #{@path} yet. Run `init` first."
  end

  def create(xml)
    raise Failure, "#{@path} already exists. Nothing was saved." if File.exist?(@path)

    update(xml)
  end

  def update(xml) = File.write(@path, xml)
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

def setting(name, default = nil)
  value = ENV[name].to_s.strip
  return value unless value.empty?

  default or raise Failure, "Set #{name} first. The top of this file lists the settings."
end

def main(args)
  return puts(File.read(__FILE__)[/^# Posts.*?(?=\n\n)/m].gsub(/^# ?/, "")) if %w[-h --help].include?(args.first)

  handle = setting("FEED_HANDLE").downcase
  store = if ENV["FEED_FILE"] then FileStore.new(ENV["FEED_FILE"])
          else S3Store.new(setting("FEED_BUCKET"), setting("FEED_KEY", "social.xml"))
          end

  if args == ["init"]
    store.create(Feed.blank(handle, setting("FEED_NAME", handle)).to_s)
    return puts("Created an empty feed for #{handle}.")
  end

  command = %w[list delete reply].include?(args.first) ? args.shift : "post"
  target = args.shift if %w[delete reply].include?(command)
  raise Failure, "Which post? Give its ID." if target.nil? && %w[delete reply].include?(command)
  raise Failure, "Put quotes around the post." if args.size > 1

  text = args.first || $stdin.read if %w[post reply].include?(command)
  feed = Feed.new(store.read, handle)

  case command
  when "list" then return feed.list.each { |guid, body| puts "#{guid}\n  #{body}" }
  when "delete"
    feed.delete(target)
    store.update(feed.to_s)
    puts "Deleted #{target}"
  else
    guid = feed.add(text, reply_to: target)
    store.update(feed.to_s)
    puts "Posted #{guid}"
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    main(ARGV.dup)
  rescue Failure => e
    abort e.message
  end
end
