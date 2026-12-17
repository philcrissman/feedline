# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../lib/feed"

class FeedTest < Minitest::Test
  NOW = Time.utc(2026, 12, 16, 14, 41)

  def setup = @feed = Feed.blank("example.net", "Ex & Co")

  def test_newest_first_with_ids_made_from_the_domain_and_time
    @feed.add("one", now: NOW)
    @feed.add("two", now: NOW + 60)
    assert_equal [["tag:example.net,2026-12-16:144200Z", "two"], ["tag:example.net,2026-12-16:144100Z", "one"]], @feed.list
  end

  def test_two_posts_in_one_second_get_different_ids
    refute_equal @feed.add("one", now: NOW), @feed.add("two", now: NOW)
  end

  def test_text_survives_exactly
    text = "a < b && \"c\"  <br> &lt;\n\n<script>x</script> 🎉 ]]>"
    id = @feed.add(text, now: NOW)
    assert_equal text, Feed.new(@feed.to_s, "example.net").text(id)
  end

  def test_control_characters_cannot_break_the_feed
    id = @feed.add("a\u0000b\u0008c\uFFFEd", now: NOW)
    assert_equal "abcd", Feed.new(@feed.to_s, "example.net").text(id)
  end

  def test_editing_keeps_the_id_date_and_reply
    id = @feed.add("one", reply_to: "tag:example.org,2026-12-16:143400Z", now: NOW)
    @feed.edit(id, "two", now: NOW + 3600)
    @feed.edit(id, "three", now: NOW + 7200)
    xml = @feed.to_s
    assert_equal "three", @feed.text(id)
    assert_includes xml, "Wed, 16 Dec 2026 14:41:00 GMT"
    assert_includes xml, "tag:example.org,2026-12-16:143400Z"
    assert_equal ["2026-12-16T16:41:00Z"], xml.scan(%r{<atom:updated>(.*?)</}).flatten
  end

  def test_adding_then_deleting_leaves_the_rest_untouched
    @feed.add("one", reply_to: "tag:example.org,2026-12-16:143400Z", now: NOW)
    before = @feed.to_s
    @feed.delete(@feed.add("two", now: NOW + 60))
    assert_equal before, @feed.to_s
  end

  def test_unknown_posts_and_bad_replies_are_refused
    assert_raises(NotFound) { @feed.delete("tag:example.net,2020-01-01:000000Z") }
    assert_raises(Failure) { @feed.add("hi", reply_to: "nope") }
    assert_raises(Failure) { @feed.add("  \n ") }
  end

  def test_posts_made_at_the_same_moment_are_all_kept
    Dir.mktmpdir do |dir|
      local = LocalFeed.new("#{dir}/social.xml")
      local.create(@feed.to_s)
      10.times.map { |i| fork { local.change("example.net") { |f| f.add("post #{i}") }; exit!(0) } }.each { |pid| Process.wait(pid) }
      assert_equal 10, Feed.new(local.read, "example.net").list.uniq(&:first).size
    end
  end
end
