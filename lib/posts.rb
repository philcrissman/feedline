# frozen_string_literal: true

# All of someone's posts, across their files.
#
# The main file has the newest ones, so it stays small however long they've been
# posting. Each month's file has every post from that month, including the newest.
# A post's ID contains its date, so anyone can tell which month's file it's in.
#
# The links between files follow RFC 5005, which some feed readers understand.
class Posts
  NEWEST = 100

  def initialize(files, handle)
    @files = files
    @main = Feed.new(files.read, handle)
    @months = {}
    @before = {}
    check_nothing_is_missing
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

  # Months are written before the main file. If that's interrupted, the main file still
  # has what it had, and the next change puts anything missing back into its month.
  def save
    copy_to_months
    trim
    link_files
    @months.each do |month, feed|
      xml = feed.to_s
      @files.write(xml, month) unless xml == @before[month]
    end
    @files.write(@main.to_s)
  end

  private

  # A month's file, read or started when it's first needed.
  def month(name)
    @months[name] ||= if @files.months.include?(name)
                        @before[name] = @files.read(name)
                        Feed.new(@before[name], @main.handle)
                      else
                        @main.blank_archive
                      end
  end

  def all_months = (@files.months + @months.keys).uniq.sort

  # The one or two files a post is in.
  def holding(guid)
    name = @main.month(guid) if @main.include?(guid) || guid.match?(Feed::TAG)
    feeds = [@main]
    feeds << month(name) if name && @files.months.include?(name)
    feeds = feeds.select { |feed| feed.include?(guid) }
    raise NotFound, "No post with the ID #{guid}." if feeds.empty?

    feeds
  end

  def copy_to_months
    @main.ids.compact.group_by { |guid| @main.month(guid) }.each do |name, guids|
      (guids - month(name).ids).each { |guid| month(name).copy(guid, from: @main) } if name
    end
  end

  def trim
    @main.ids.drop(NEWEST).compact.each { |guid| @main.delete(guid) if @main.month(guid) }
  end

  def link_files
    names = all_months
    started = @months.keys - @files.months
    started.each { |name| (later = names[names.index(name) + 1]) && month(later) }
    @months.each_key do |name|
      place = names.index(name)
      month(name).link("prev-archive", place.positive? ? @files.name(names[place - 1]) : nil)
    end
    @main.link("archives", names.last && @files.name(names.last))
    older = names.reverse.find { |name| (month(name).ids - @main.ids).any? && older_than_main?(name) }
    @main.link("prev-archive", older && @files.name(older))
  end

  def older_than_main?(name)
    oldest = @main.ids.compact.last
    oldest.nil? || (last = @main.month(oldest)).nil? || name <= last
  end

  # Without this, a FEED_PULL that only fetches the main file would start a new, nearly
  # empty file for this month, then publish it over the real one.
  def check_nothing_is_missing
    newest = @main.linked("archives") or return
    return if @files.months.any? { |name| @files.name(name) == newest }

    raise Failure, "#{newest} is missing, so nothing was changed. FEED_PULL has to fetch the " \
                   "monthly files too. The README has examples."
  end
end
