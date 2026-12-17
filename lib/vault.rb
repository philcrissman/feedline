# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "openssl"
require "securerandom"

# Who may post: passkeys, signed-in sessions and the setup code, in one private file.
#
# Session tokens and setup codes are stored as hashes, so a leaked copy of the file
# can't be used to sign in. Passkeys are public keys, which are no use to a thief.
class Vault
  SESSION_LIFE = 90 * 86_400
  CHALLENGE_LIFE = 5 * 60
  VERIFIED_LIFE = 10 * 60

  Session = Struct.new(:digest, :verified) do
    alias_method :verified?, :verified
  end

  def initialize(path, clock: -> { Time.now.to_i })
    @path = File.expand_path(path)
    @clock = clock
    FileUtils.mkdir_p(File.dirname(@path), mode: 0o700)
  end

  # ---- The setup code, which lets someone register a passkey ----

  def new_setup_code
    code = SecureRandom.alphanumeric(20).downcase.scan(/.{5}/).join("-")
    update { |data| data["setup"] = digest(code) }
    code
  end

  def setup_code?(code)
    expected = read["setup"]
    !expected.nil? && same?(expected, digest(code.to_s.strip.downcase))
  end

  # ---- Passkeys ----

  def empty? = read["passkeys"].empty?
  def user_id = read["user_id"]
  def passkeys = read["passkeys"]
  def passkey(id) = passkeys.find { |key| key["id"] == id }

  # A setup code works once, so registering with one uses it up in the same step.
  def add_passkey(id:, public_key:, sign_count:, setup_code: nil)
    update do |data|
      if setup_code
        next false unless data["setup"] && same?(data["setup"], digest(setup_code.to_s.strip.downcase))

        data["setup"] = nil
      end
      data["passkeys"] << { "id" => id, "public_key" => public_key, "sign_count" => sign_count, "added" => now }
      true
    end
  end

  def used_passkey(id, sign_count)
    update { |data| data["passkeys"].find { |key| key["id"] == id }&.store("sign_count", sign_count) }
  end

  # ---- Sessions ----

  def start_session
    token = SecureRandom.urlsafe_base64(32)
    update { |data| data["sessions"][digest(token)] = { "expires" => now + SESSION_LIFE, "verified" => now } }
    token
  end

  def session(token)
    return if token.to_s.empty?

    found = read["sessions"][digest(token)]
    Session.new(digest(token), now - found["verified"] < VERIFIED_LIFE) if found && found["expires"] > now
  end

  def end_session(token) = update { |data| data["sessions"].delete(digest(token.to_s)) }

  # For a lost device: forget every passkey and sign everyone out.
  def reset
    update { |data| data.merge!("passkeys" => [], "sessions" => {}) }
    new_setup_code
  end

  # ---- Challenges ----
  #
  # A challenge goes to the browser in a signed cookie, so strangers asking for
  # thousands of them don't fill anything up. Only correctly answered ones are remembered.

  def seal_challenge(challenge, purpose)
    body = [JSON.generate([challenge, purpose, now + CHALLENGE_LIFE])].pack("m0")
    "#{body}.#{sign(body)}"
  end

  def open_challenge(sealed, purpose)
    body, signature = sealed.to_s.split(".", 2)
    return unless body && signature && same?(sign(body), signature)

    challenge, sealed_for, expires = JSON.parse(body.unpack1("m0"))
    challenge if sealed_for == purpose && expires > now
  end

  # Call once a challenge has been answered correctly. False if it already had been.
  def use_challenge(challenge)
    update do |data|
      next false if data["used"].key?(challenge)

      data["used"][challenge] = now + CHALLENGE_LIFE
      true
    end
  end

  private

  def now = @clock.call
  def digest(text) = Digest::SHA256.hexdigest(text)
  def same?(one, two) = OpenSSL.secure_compare(one, two)
  def sign(body) = OpenSSL::HMAC.hexdigest("SHA256", read["secret"], body)

  def read
    JSON.parse(File.read(@path))
  rescue Errno::ENOENT
    update(&:itself)
  end

  def update
    File.open("#{@path}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      data = File.exist?(@path) ? JSON.parse(File.read(@path)) : blank
      result = yield data
      %w[sessions used].each { |kind| data[kind].reject! { |_, v| (v.is_a?(Hash) ? v["expires"] : v) <= now } }
      File.write("#{@path}.new", JSON.pretty_generate(data), perm: 0o600)
      File.rename("#{@path}.new", @path)
      result
    end
  end

  def blank
    { "user_id" => SecureRandom.urlsafe_base64(32), "secret" => SecureRandom.hex(32),
      "setup" => nil, "passkeys" => [], "sessions" => {}, "used" => {} }
  end
end
