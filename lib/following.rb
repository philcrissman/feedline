# frozen_string_literal: true

require "fileutils"
require "rexml/document"
require "uri"
require_relative "safe_file"

# The feeds you follow, kept as OPML: the format feed readers use to swap
# subscriptions. Private, because who you follow says a lot about you.
class Following
  LIMIT = 1_000
  HANDLE = /\A(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]\z/

  # A handle is nil for an ordinary feed, followed by its URL.
  Entry = Struct.new(:url, :handle) do
    def self.from(data)
      return unless data.is_a?(Hash)

      url, handle = data.values_at("url", "handle")
      entry = new(url, handle)
      entry if entry.valid_url? && (handle.nil? || (handle.is_a?(String) && handle.match?(HANDLE)))
    end

    def valid_url?
      return false unless url.is_a?(String) && url.length <= 2_000

      uri = URI.parse(url)
      !uri.host.to_s.empty? && (uri.scheme == "https" || (uri.scheme == "http" && uri.host == "localhost"))
    rescue URI::InvalidURIError
      false
    end
  end

  def initialize(path)
    @path = File.expand_path(path)
    FileUtils.mkdir_p(File.dirname(@path), mode: 0o700)
  end

  def list
    return [] unless File.exist?(@path)

    REXML::Document.new(File.read(@path, encoding: "UTF-8")).get_elements("opml/body/outline").map do |outline|
      Entry.new(outline.attributes["xmlUrl"], outline.attributes["htmlUrl"]&.then { |url| URI(url).host })
    end
  end

  # Adds whichever of these aren't there yet. False if that would be too many.
  def add(entries)
    change do |list|
      merged = (list + entries).uniq(&:url)
      merged.size <= LIMIT && merged
    end
  end

  def remove(url) = change { |list| list.reject { |entry| entry.url == url } }

  private

  def change
    SafeFile.lock(@path, perm: 0o600) do
      result = yield list
      SafeFile.write(@path, to_opml(result), perm: 0o600) if result
      result
    end
  end

  def to_opml(entries)
    doc = REXML::Document.new('<opml version="2.0"><head><title>Following</title></head><body/></opml>')
    doc << REXML::XMLDecl.new("1.0", "UTF-8")
    entries.each do |entry|
      outline = doc.root.elements["body"].add_element("outline", "type" => "rss", "text" => entry.handle || entry.url,
                                                                 "xmlUrl" => entry.url)
      outline.add_attribute("htmlUrl", "https://#{entry.handle}/") if entry.handle
    end
    "#{doc}\n"
  end
end
