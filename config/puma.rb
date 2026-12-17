# frozen_string_literal: true

# One process is plenty, and it keeps startup simple.
workers 0
threads 1, 5
port ENV.fetch("PORT", 9292)
environment "production"
