# Build the gems in one stage, so the compilers don't end up in the final image.
FROM ruby:3.3-slim AS gems
RUN apt-get update && apt-get install -y --no-install-recommends build-essential libssl-dev pkg-config
WORKDIR /app
COPY Gemfile Gemfile.lock* ./
# Not `bundle config --local`: this image keeps that outside /app, so it wouldn't be copied.
ENV BUNDLE_PATH=/app/vendor/bundle BUNDLE_WITHOUT=test
RUN bundle install

FROM ruby:3.3-slim
RUN useradd --create-home feed
WORKDIR /app
ENV BUNDLE_PATH=/app/vendor/bundle BUNDLE_WITHOUT=test
COPY --from=gems /app ./
COPY config.ru server.rb ./
COPY config ./config
COPY lib ./lib
COPY client ./client
COPY bin/feedline /usr/local/bin/feedline

EXPOSE 8080
ENTRYPOINT ["feedline"]
CMD ["serve"]
