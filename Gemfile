source "https://rubygems.org"

# Gems used to preview the site locally. GitHub Pages builds the live site
# with its own fixed set of gems, so this file only affects local previews.
#
#     bundle install
#     bundle exec jekyll serve --livereload

gem "github-pages", group: :jekyll_plugins

# Ruby 3+ no longer bundles a web server, which `jekyll serve` needs.
gem "webrick"

# Windows has no built-in timezone database; Jekyll needs one for `timezone:`.
gem "tzinfo-data", platforms: [:windows]
group :jekyll_plugins do
  gem "jekyll-feed"
  gem "jekyll-sitemap"
end
