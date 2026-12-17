# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../lib/feed"

class PostsTest < Minitest::Test
  START = Time.utc(2026, 10, 30, 12)

  def setup
    @dir = Dir.mktmpdir
    @files = LocalFeed.new("#{@dir}/social.xml")
    @files.create(Feed.blank("example.net", "Ex & Co").to_s)
  end

  def teardown = FileUtils.remove_entry(@dir)

  def change(&) = @files.change("example.net", &)
  def feed(month = nil) = Feed.new(@files.read(month), "example.net")
  def names = Dir.children(@dir).grep(/xml\z/).sort

  # One post every six hours, from 30 October.
  def add(count, from: 0)
    change { |posts| Array.new(count) { |i| posts.add("post #{from + i}", now: START + ((from + i) * 21_600)) } }
  end

  # Follows the links the way a client does, and returns every post it finds.
  def walk
    found = feed.list
    name = feed.linked("prev-archive")
    while name
      archive = feed(name[/\d{4}-\d{2}/])
      found |= archive.list
      name = archive.linked("prev-archive")
    end
    found.map(&:last)
  end

  def test_a_short_feed_has_everything_and_no_older_link
    add(5)
    assert_equal %w[social-2026-10.xml social.xml], names
    assert_equal feed.list, feed("2026-10").list
    assert_nil feed.linked("prev-archive")
    assert_equal "social-2026-10.xml", feed.linked("archives")
  end

  def test_the_main_file_stays_small_and_nothing_is_lost
    300.times.each_slice(7) { |slice| add(slice.size, from: slice.first) }
    assert_equal 100, feed.list.size
    assert_equal "post 299", feed.list.first.last
    assert_equal 299.downto(0).map { |i| "post #{i}" }, walk
    assert_equal %w[2026-10 2026-11 2026-12 2027-01], @files.months
    assert_equal %w[2026-10 2026-11 2026-12 2027-01].sum { |month| feed(month).list.size }, 300
  end

  def test_links_go_from_each_month_to_the_one_before
    add(300)
    assert_equal "social-2026-12.xml", feed.linked("prev-archive")
    assert_equal "social-2026-11.xml", feed("2026-12").linked("prev-archive")
    assert_nil feed("2026-10").linked("prev-archive")
    assert_includes @files.read("2026-11"), "<fh:archive/>"
  end

  def test_old_posts_can_be_edited_and_deleted
    ids = add(150)
    change { |posts| posts.edit(ids[0], "changed") }
    change { |posts| posts.delete(ids[1]) }
    refute_includes feed.ids, ids[0]
    assert_equal "changed", feed("2026-10").text(ids[0])
    assert_equal "changed", Posts.new(@files, "example.net").text(ids[0])
    refute_includes walk, "post 1"
    assert_equal 149, walk.size
  end

  def test_recent_posts_change_in_both_files
    ids = add(3)
    change { |posts| posts.edit(ids[2], "changed") }
    change { |posts| posts.delete(ids[1]) }
    assert_equal ["changed", "post 0"], feed.list.map(&:last)
    assert_equal @files.read[%r{<item>.*</item>}m], @files.read("2026-10")[%r{<item>.*</item>}m]
  end

  def test_deleting_everything_and_starting_again
    ids = add(3)
    change { |posts| ids.each { |id| posts.delete(id) } }
    assert_empty feed.list
    assert_empty feed("2026-10").list
    add(1, from: 10)
    assert_equal ["post 10"], walk
  end

  def test_a_long_feed_from_before_monthly_files_is_split_up
    old = Feed.blank("example.net", "Ex")
    250.times { |i| old.add("post #{i}", now: START + (i * 21_600)) }
    @files.write(old.to_s)
    add(1, from: 250)
    assert_equal 100, feed.list.size
    assert_equal 250.downto(0).map { |i| "post #{i}" }, walk
  end

  def test_replies_and_awkward_text_survive_the_move
    text = "a < b && \"c\"  <br> &lt;\n\n<script>x</script> \u{1F389} ]]>"
    id = change { |posts| posts.add(text, reply_to: "tag:example.org,2026-12-16:143400Z", now: START) }
    change { |posts| posts.edit(id, "#{text}!") }
    add(120, from: 1)
    refute_includes feed.ids, id
    assert_equal "#{text}!", feed("2026-10").text(id)
    archive = REXML::Document.new(@files.read("2026-10"))
    assert_equal "tag:example.org,2026-12-16:143400Z",
                 REXML::XPath.first(archive, "//t:in-reply-to/@ref", "t" => Feed::THREADING).value
    assert REXML::XPath.first(archive, "//a:updated", "a" => Feed::ATOM)
  end

  def test_a_month_that_was_not_fetched_stops_everything
    add(5)
    File.delete("#{@dir}/social-2026-10.xml")
    before = @files.read
    error = assert_raises(Failure) { add(1, from: 5) }
    assert_match(/social-2026-10.xml is missing/, error.message)
    assert_equal before, @files.read
    assert_equal %w[social.xml], names
  end

  def test_an_interrupted_save_is_repaired
    ids = add(3)
    month = feed("2026-10")
    month.delete(ids[2])
    @files.write(month.to_s, "2026-10")
    add(1, from: 3)
    assert_equal ["post 3", "post 2", "post 1", "post 0"], feed("2026-10").list.map(&:last)
  end

  def test_unpublished_posts_survive_the_next_one
    Dir.mktmpdir do |web|
      files = LocalFeed.new("#{@dir}/social.xml", pull: "cp #{web}/social*.xml .",
                                                  publish: "test ! -e #{web}/down && cp social*.xml #{web}/")
      File.delete("#{@dir}/social.xml")
      files.create(Feed.blank("example.net", "Ex").to_s)
      post = ->(text, time) { files.change("example.net") { |posts| posts.add(text, now: START + time) } }
      post.call("one", 0) && files.publish
      File.write("#{web}/down", "")
      post.call("two", 60)
      assert_raises(NotPublished) { files.publish }
      post.call("three", 120)
      assert_raises(NotPublished) { files.publish }
      File.delete("#{web}/down")
      files.publish
      File.delete("#{@dir}/social.xml")
      post.call("four", 180)
      assert_equal %w[four three two one], feed.list.map(&:last)
    end
  end

  def test_unknown_posts
    add(1)
    %w[tag:example.net,2020-01-01:000000Z tag:example.net,2026-10-01:000000Z tag:other.example,2026-10-30:120000Z
       nope ../../etc].each { |id| assert_raises(NotFound, id) { change { |posts| posts.delete(id) } } }
  end

  def test_names_follow_the_main_file
    assert_equal "my.feed-2026-12.rss", LocalFeed.new("#{@dir}/my.feed.rss").name("2026-12")
    File.write("#{@dir}/other-2026-12.xml", "")
    File.write("#{@dir}/social-2026-12.xml.bak", "")
    assert_empty @files.months
  end
end
