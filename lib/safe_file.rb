# frozen_string_literal: true

# Files that are never half-written, and only changed by one program at a time.
module SafeFile
  module_function

  def lock(path, perm: 0o644)
    File.open("#{path}.lock", File::RDWR | File::CREAT, perm) do |file|
      file.flock(File::LOCK_EX)
      yield
    end
  end

  # Writes a new file and swaps it in, so a crash leaves the old one whole.
  def write(path, content, perm: 0o644)
    File.write("#{path}.new", content, perm:)
    File.rename("#{path}.new", path)
  end
end
