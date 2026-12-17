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
  def feed(part = nil) = Feed.new(@files.read(part), "example.net")
  def names = Dir.children(@dir).grep(/xml\z/).sort

  # One post every six hours, from 30 October.
  def add(count, from: 0)
    change { |posts| Array.new(count) { |i| posts.add("post #{from + i}", now: START + ((from + i) * 21_600)) } }
  end

  # Archives hold 500 posts, which would make these tests slow.
  def with_archives_of(count)
    before = Posts::ARCHIVE_POSTS
    Posts.send(:remove_const, :ARCHIVE_POSTS)
    Posts.const_set(:ARCHIVE_POSTS, count)
    yield
  ensure
    Posts.send(:remove_const, :ARCHIVE_POSTS)
    Posts.const_set(:ARCHIVE_POSTS, before)
  end

  def part(name) = name[/social-(.*)\.xml/, 1]

  def archives
    return [] unless @files.exist?("archives")

    REXML::Document.new(@files.read("archives")).get_elements("//outline").map do |outline|
      [Time.httpdate(outline.attributes["created"]), part(outline.attributes["xmlUrl"])]
    end
  end

  # Follows the links the way a client does, and returns every post it finds.
  def walk
    found = feed.list
    name = feed.linked("prev-archive")
    while name
      archive = feed(part(name))
      found |= archive.list
      name = archive.linked("prev-archive")
    end
    found.map(&:last)
  end

  # Finds one post from its ID and the list alone, the way a client does.
  def look_up(guid)
    start = archives.select { |time, _| time <= Feed.time_in(guid) }.last || archives.first
    feed(start.last).text(guid)
  end

  def test_a_short_feed_has_everything_and_no_older_link
    add(5)
    assert_equal %w[social-2026-10-30.xml social-archives.xml social.xml], names
    assert_equal feed.list, feed("2026-10-30").list
    assert_nil feed.linked("prev-archive")
    assert_equal "social-archives.xml", feed.linked("archives")
  end

  def test_files_stay_small_and_nothing_is_lost
    with_archives_of(120) do
      ids = 400.times.each_slice(7).flat_map { |slice| add(slice.size, from: slice.first) }
      assert_equal 100, feed.list.size
      assert_equal 399.downto(0).map { |i| "post #{i}" }, walk
      assert_equal [120, 120, 120, 40], (archives.map { |_, name| feed(name).list.size })
      ids.each_with_index { |id, i| assert_equal "post #{i}", look_up(id) }
    end
  end

  def test_someone_who_rarely_posts_has_one_archive
    150.times.each_slice(50) { |slice| change { |posts| slice.each { |i| posts.add("post #{i}", now: START + (i * 2_592_000)) } } }
    assert_equal 1, archives.size
    assert_equal 150, walk.size
  end

  def test_several_archives_in_one_day
    with_archives_of(10) do
      ids = change { |posts| Array.new(35) { |i| posts.add("post #{i}", now: START + i) } }
      assert_equal %w[2026-10-30 2026-10-30-2 2026-10-30-3 2026-10-30-4], archives.map(&:last)
      ids.each_with_index { |id, i| assert_equal "post #{i}", look_up(id) }
    end
  end

  def test_long_posts_fill_an_archive_sooner
    change { |posts| 60.times { |i| posts.add("#{i} #{"x" * 9_990}", now: START + (i * 60)) } }
    assert_equal 2, archives.size
    assert_operator @files.read(archives.first.last).bytesize, :<, 520_000
  end

  def test_links_go_from_each_archive_to_the_one_before
    with_archives_of(90) do
      add(200)
      names = archives.map { |_, name| "social-#{name}.xml" }
      assert_equal [nil, *names[0..1]], (archives.map { |_, name| feed(name).linked("prev-archive") })
      assert_equal names[1], feed.linked("prev-archive")
      assert_includes @files.read(archives.first.last), "<fh:archive/>"
    end
  end

  def test_old_posts_can_be_edited_and_deleted
    ids = add(150)
    change { |posts| posts.edit(ids[0], "changed") }
    change { |posts| posts.delete(ids[1]) }
    refute_includes feed.ids, ids[0]
    assert_equal "changed", feed("2026-10-30").text(ids[0])
    assert_equal "changed", Posts.new(@files, "example.net").text(ids[0])
    refute_includes walk, "post 1"
    assert_equal 149, walk.size
  end

  def test_recent_posts_change_in_both_files
    ids = add(3)
    change { |posts| posts.edit(ids[2], "changed") }
    change { |posts| posts.delete(ids[1]) }
    assert_equal ["changed", "post 0"], feed.list.map(&:last)
    assert_equal @files.read[%r{<item>.*</item>}m], @files.read("2026-10-30")[%r{<item>.*</item>}m]
  end

  def test_deleting_everything_and_starting_again
    ids = add(3)
    change { |posts| ids.each { |id| posts.delete(id) } }
    assert_empty feed.list
    assert_empty feed("2026-10-30").list
    add(1, from: 10)
    assert_equal ["post 10"], walk
  end

  def test_a_long_feed_from_before_archives_is_split_up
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
    assert_equal "#{text}!", feed("2026-10-30").text(id)
    archive = REXML::Document.new(@files.read("2026-10-30"))
    assert_equal "tag:example.org,2026-12-16:143400Z",
                 REXML::XPath.first(archive, "//t:in-reply-to/@ref", "t" => Feed::THREADING).value
    assert REXML::XPath.first(archive, "//a:updated", "a" => Feed::ATOM)
  end

  def test_a_file_that_was_not_fetched_stops_everything
    add(5)
    before = @files.read
    %w[social-2026-10-30.xml social-archives.xml].each do |name|
      File.rename("#{@dir}/#{name}", "#{@dir}/hidden")
      error = assert_raises(Failure) { add(1, from: 5) }
      assert_match(/#{name} is missing/, error.message)
      assert_equal before, @files.read
      refute_includes names, name
      File.rename("#{@dir}/hidden", "#{@dir}/#{name}")
    end
  end

  def test_a_damaged_list_stops_everything
    add(5)
    ["", "<opml", "<opml><body/></opml>", "<opml><body><outline text='2026-10-30' created='nonsense'/></body></opml>",
     "<opml><body><outline text='../x' created='Fri, 30 Oct 2026 12:00:00 GMT'/></body></opml>"].each do |bad|
      @files.write(bad, "archives")
      assert_raises(Failure, bad) { add(1, from: 5) }
    end
  end

  def test_an_interrupted_save_is_repaired
    ids = add(3)
    month = feed("2026-10-30")
    month.delete(ids[2])
    @files.write(month.to_s, "2026-10-30")
    add(1, from: 3)
    assert_equal ["post 3", "post 2", "post 1", "post 0"], feed("2026-10-30").list.map(&:last)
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

  def test_listing_by_date
    add(10)
    posts = Posts.new(@files, "example.net")
    assert_equal 2, posts.list("2026-10-30").size
    assert_equal 6, posts.list("2026-10").size
    assert_equal 10, posts.list("2026").size
    assert_empty posts.list("2025")
  end

  def test_names_follow_the_main_file
    assert_equal "my.feed-2026-12-03.rss", LocalFeed.new("#{@dir}/my.feed.rss").name("2026-12-03")
    assert_raises(ArgumentError) { @files.read("../../etc/passwd") }
  end
end
