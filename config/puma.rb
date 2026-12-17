# frozen_string_literal: true

# One process is plenty, and it keeps startup simple.
workers 0
# More than Fetcher::AT_ONCE, so slow sites can't keep people from reading your feed.
threads 1, 16
port ENV.fetch("PORT", 9292)
environment "production"
