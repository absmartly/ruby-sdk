# frozen_string_literal: true

source "https://rubygems.org"

# Specify your gem's dependencies in absmartly.gemspec
gemspec

gem "rake", "~> 13.0"
gem "murmurhash3"
gem "faraday"
gem "faraday-net_http_persistent"
gem "connection_pool", "< 3"
# faraday 2.8 requires logger, which is no longer a default gem from Ruby 3.5/4.0.
gem "logger"

group :test do
  gem "rspec", "~> 3.5"
  # Specs use OpenStruct doubles; ostruct is no longer a default gem from Ruby 3.5/4.0.
  gem "ostruct"
  # The optional br decoder for the context fetch. Its CVE-2026-111497-fixed
  # releases (>= 0.9.1) need Ruby 3.1, so older Rubies run without it.
  gem "brotli", ">= 0.9.1", install_if: -> { RUBY_ENGINE == "ruby" && RUBY_VERSION >= "3.1" }
end

group :develop do
  gem "irb"
  gem "byebug"
  gem "rubocop", "~> 1.21"
end
