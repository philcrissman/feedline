#!/usr/bin/env ruby
# frozen_string_literal: true

# Posts to a social feed: an RSS file you can host anywhere.
#
#   post.rb init                      create an empty feed (refuses to overwrite one)
#   post.rb "Hello, web."             add a post
#   post.rb reply TAG "Agreed."       reply to the post with this ID
#   post.rb edit TAG "Better."        change a post
#   post.rb list                      show your newest posts and their IDs
#   post.rb list 2026-12              show the posts from a year, month or day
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

require_relative "lib/feed"

def main(args)
  return puts(File.read(__FILE__)[/^# Posts.*?(?=\n\n)/m].gsub(/^# ?/, "")) if %w[-h --help].include?(args.first)

  handle = Settings.handle
  local = Settings.local_feed

  if args == ["init"]
    local.create(Feed.blank(handle, Settings.name).to_s)
    return puts("Created an empty feed for #{handle}.")
  end
  if args == ["publish"]
    raise Failure, "Set FEED_PUBLISH first. The README has examples." unless local.publishes?

    local.publish
    return puts("Published.")
  end

  command = %w[list delete edit reply].include?(args.first) ? args.shift : "post"
  target = args.shift if %w[delete edit reply].include?(command)
  raise Failure, "Which post? Give its ID." if target.nil? && %w[delete edit reply].include?(command)
  raise Failure, "Put quotes around the post." if args.size > 1

  if command == "list"
    date = args.first
    raise Failure, "Write the date like 2026, 2026-12 or 2026-12-03." unless date.nil? || date.match?(/\A\d{4}(-\d{2}){0,2}\z/)

    posts = date ? Posts.new(local, handle).list(date) : Feed.new(local.read, handle).list
    return posts.each { |guid, text| puts "#{guid}\n  #{text.gsub("\n", "\n  ")}" }
  end

  text = args.first || $stdin.read unless command == "delete"
  done = local.change(handle) do |posts|
    case command
    when "delete" then posts.delete(target) && "Deleted #{target}"
    when "edit" then posts.edit(target, text); "Edited #{target}"
    else "Posted #{posts.add(text, reply_to: target)}"
    end
  end
  local.publish
  puts done
  warn "It's only on this machine so far. Set FEED_PUBLISH to put it online." unless local.publishes?
end

if $PROGRAM_NAME == __FILE__
  begin
    main(ARGV.dup)
  rescue Failure => e
    abort e.message
  end
end
