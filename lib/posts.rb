# frozen_string_literal: true

# All of someone's posts, across their files.
#
#   social.xml              the newest posts, so it stays small
#   social-2026-12-03.xml   every post from then until the next archive starts
#   social-archives.xml     a list of the archives, and when each one starts
#
# An archive has every post from its stretch of time, including any still in the main
# file. When the last one is full, the next post starts a new one, so someone who rarely
# posts has one file for years and someone who never stops has one every few days.
#
# A post's ID says when it was posted, so the list is enough to find which file it's in.
class Posts
  NEWEST = 100
  ARCHIVE_POSTS = 500
  ARCHIVE_BYTES = 500_000
  INDEX = "archives"

  Archive = Struct.new(:start, :part)

  def initialize(files, handle)
    @files = files
    @main = Feed.new(files.read, handle)
    @open = {}
    @before = {}
    @archives = read_index
  end

  def add(text, **options) = @main.add(text, **options)

  def edit(guid, text, now: Time.now)
    holding(guid).each { |feed| feed.edit(guid, text, now:) }
  end

  def delete(guid)
    holding(guid).each { |feed| feed.delete(guid) }
  end

  def text(guid) = holding(guid).first.text(guid)
  def count_since(time) = @main.count_since(time)

  # Posts from a year, month or day, such as "2026-12", newest first.
  def list(date)
    @archives.reverse.flat_map { |archive| open(archive).list }.select { |guid, _| guid.to_s.include?(",#{date}") }
  end

  # The main file goes last. If this is interrupted, it still has what it had, and the
  # next change puts anything missing back into the archives.
  def save
    copy_to_archives
    trim
    link_files
    @open.each do |part, feed|
      xml = feed.to_s
      @files.write(xml, part) unless xml == @before[part]
    end
    @files.write(index, INDEX)
    @files.write(@main.to_s)
  end

  private

  def open(archive)
    @open[archive.part] ||= begin
      @before[archive.part] = @files.read(archive.part)
      Feed.new(@before[archive.part], @main.handle)
    end
  end

  # The last archive that had started by then. The first one also has anything earlier.
  def archive_at(time) = @archives.reverse.find { |archive| archive.start <= time } || @archives.first

  # The one or two files a post is in.
  def holding(guid)
    time = Feed.time_in(guid) || (@main.time(guid) if @main.include?(guid))
    archive = archive_at(time) if time
    feeds = [@main, (open(archive) if archive)].compact.select { |feed| feed.include?(guid) }
    raise NotFound, "No post with the ID #{guid}." if feeds.empty?

    feeds
  end

  def copy_to_archives
    dated = @main.ids.compact.filter_map { |guid| (time = @main.time(guid)) && [time, guid] }
    dated.sort.each do |time, guid|
      archive = archive_at(time)
      next if archive && open(archive).include?(guid)

      archive = start_archive(time) if archive.nil? || (archive == @archives.last && full?(open(archive), time))
      open(archive).copy(guid, from: @main)
    end
  end

  def full?(feed, time)
    newest = feed.ids.first
    newest && feed.time(newest) < time && (feed.ids.size >= ARCHIVE_POSTS || feed.to_s.bytesize >= ARCHIVE_BYTES)
  end

  def start_archive(time)
    date = time.strftime("%Y-%m-%d")
    taken = @archives.map(&:part)
    part = [date, *(2..).lazy.map { |n| "#{date}-#{n}" }.first(taken.size + 1)].find { |name| !taken.include?(name) }
    archive = Archive.new(time, part)
    @open[part] = @main.blank_archive
    @open[part].link("prev-archive", @archives.last && @files.name(@archives.last.part))
    @archives << archive
    archive
  end

  def trim
    @main.ids.drop(NEWEST).compact.each { |guid| @main.delete(guid) if @main.time(guid) }
  end

  def link_files
    @main.link("archives", @files.name(INDEX))
    older = @archives.reverse.find { |archive| (open(archive).ids - @main.ids).any? }
    @main.link("prev-archive", older && @files.name(older.part))
  end

  # ---- The list of archives, as OPML: a list of feeds ----

  def index
    doc = REXML::Document.new('<opml version="2.0"><head><title>Archives</title></head><body/></opml>')
    doc << REXML::XMLDecl.new("1.0", "UTF-8")
    body = doc.root.elements["body"]
    @archives.each do |archive|
      body.add_element("outline", "type" => "rss", "text" => archive.part, "xmlUrl" => @files.name(archive.part),
                                  "created" => archive.start.httpdate)
    end
    "#{doc}\n"
  end

  # Without these checks, a FEED_PULL that only fetches the main file would start a new,
  # nearly empty archive, then publish it over the real one.
  def read_index
    return [] unless @main.linked("archives")

    missing!(INDEX) unless @files.exist?(INDEX)
    outlines = REXML::Document.new(@files.read(INDEX)).get_elements("opml/body/outline")
    archives = outlines.map { |o| Archive.new(Time.httpdate(o.attributes["created"]).utc, o.attributes["text"]) }
    raise ArgumentError, "the list is empty" if archives.empty?

    archives.each { |archive| missing!(archive.part) unless @files.exist?(archive.part) }
    archives.sort_by(&:start)
  rescue REXML::ParseException, ArgumentError, TypeError
    raise Failure, "#{@files.name(INDEX)} is damaged, so nothing was changed."
  end

  def missing!(part)
    raise Failure, "#{@files.name(part)} is missing, so nothing was changed. FEED_PULL has to fetch " \
                   "all the social*.xml files. The README has examples."
  end
end
