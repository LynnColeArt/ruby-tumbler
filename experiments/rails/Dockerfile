ARG BASE=tumbler-native-dev:local
FROM ${BASE}
RUN apk add --no-cache sqlite-dev yaml-dev libffi-dev pkgconf make g++ musl-dev tzdata
WORKDIR /rails
COPY experiments/rails/Gemfile experiments/rails/Gemfile.lock ./
ENV BUNDLE_FROZEN=true BUNDLE_WITHOUT=development
RUN gem install bundler -v 2.6.9 --no-document && bundle _2.6.9_ install --jobs 4
RUN gem install stackprof -v 0.2.28 --no-document
WORKDIR /tumbler
