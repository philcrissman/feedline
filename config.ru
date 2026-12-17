# frozen_string_literal: true

require_relative "server"

begin
  run FeedServer.configure_from_env
rescue Failure => e
  abort e.message
end
