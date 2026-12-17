# Build the gems in one stage, so the compilers don't end up in the final image.
FROM ruby:3.3-slim AS gems
RUN apt-get update && apt-get install -y --no-install-recommends build-essential libssl-dev pkg-config
WORKDIR /app
COPY Gemfile Gemfile.lock* ./
RUN bundle config set --local without test && bundle config set --local path vendor/bundle && bundle install

FROM ruby:3.3-slim
RUN useradd --create-home feed
WORKDIR /app
COPY --from=gems /app ./
COPY config.ru server.rb ./
COPY config ./config
COPY lib ./lib
COPY client ./client
COPY bin/feedline /usr/local/bin/feedline

EXPOSE 8080
ENTRYPOINT ["feedline"]
CMD ["serve"]
