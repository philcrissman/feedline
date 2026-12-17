# frozen_string_literal: true

require_relative "server"

run FeedServer.configure_from_env
