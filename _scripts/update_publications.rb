# Rebuilds _data/publications.yml from your ORCID record.
#
#   ruby _scripts/update_publications.rb
#
# It reads your ORCID iD from _config.yml (author.orcid), fetches your works,
# fills in authors, journal names and dates from Crossref/DataCite using each
# DOI, then applies the hand-made adjustments in _data/publications_overrides.yml.
# A GitHub Action runs this weekly, so you normally don't need to run it yourself.

require "json"
require "yaml"
require "net/http"
require "uri"
require "cgi"
require "date"

ROOT          = File.expand_path("..", __dir__)
CONFIG_FILE   = File.join(ROOT, "_config.yml")
OVERRIDE_FILE = File.join(ROOT, "_data", "publications_overrides.yml")
OUTPUT_FILE   = File.join(ROOT, "_data", "publications.yml")
USER_AGENT    = "personal-website-publications-script/1.0"

# ---------------------------------------------------------------- helpers

def get_json(url, accept: "application/json")
  uri = URI(url)
  req = Net::HTTP::Get.new(uri, "Accept" => accept, "User-Agent" => USER_AGENT)
  3.times do |attempt|
    res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 15, read_timeout: 30) { |h| h.request(req) }
    return JSON.parse(res.body) if res.is_a?(Net::HTTPSuccess)
    return nil if res.is_a?(Net::HTTPNotFound)
    sleep(2 * (attempt + 1))
  end
  nil
rescue StandardError => e
  warn "  ! #{url}: #{e.message}"
  nil
end

def norm_doi(doi)
  return nil if doi.nil? || doi.to_s.strip.empty?
  doi.to_s.strip.downcase.sub(%r{\Ahttps?://(dx\.)?doi\.org/}, "")
end

# Lower-case, letters and digits only: used to match the same paper across sources.
def norm_title(title)
  title.to_s.downcase.gsub(/<[^>]+>/, "").gsub(/[^a-z0-9]+/, "")
end

def clean_text(text)
  CGI.unescapeHTML(text.to_s.gsub(/<[^>]+>/, "")).gsub(/\s+/, " ").tr("‐‑", "--").strip
end

NAME_PARTICLES = %w[de da del der di du la le van von dos das].freeze

# "Callum John R." + "Murphy-Barltrop" -> "C. J. R. Murphy-Barltrop"
def format_author(given, family)
  family = clean_text(family)
  given  = clean_text(given)
  # Keep particles with the surname: "Miguel de" + "Carvalho" -> "M. de Carvalho".
  words = given.split(/\s+/)
  while words.size > 1 && NAME_PARTICLES.include?(words.last)
    family = "#{words.pop} #{family}"
  end
  given = words.join(" ")
  return family if given.empty?
  initials = given.split(/\s+/).map do |part|
    part.split("-").map { |p| p.delete(".")[0] }.compact.map { |c| "#{c.upcase}." }.join("-")
  end
  "#{initials.reject(&:empty?).join(" ")} #{family}".strip
end

# Split "Callum John Murphy-Barltrop" (ORCID credit names) into given/family.
def format_credit_name(name)
  parts = clean_text(name).split(/\s+/)
  return parts.join(" ") if parts.size < 2
  format_author(parts[0..-2].join(" "), parts[-1])
end

def date_from_parts(parts)
  y, m, d = Array(parts).map(&:to_i)
  return nil if y.nil? || y.zero?
  format("%04d-%02d-%02d", y, (m.nil? || m.zero?) ? 1 : m, (d.nil? || d.zero?) ? 1 : d)
end

# ---------------------------------------------------------------- sources

def fetch_crossref(doi)
  data = get_json("https://api.crossref.org/works/#{URI.encode_www_form_component(doi)}")
  return nil unless data && data["message"]
  m = data["message"]
  venue =
    if m["type"] == "dissertation"
      "PhD thesis, #{clean_text(Array(m["institution"]).first&.fetch("name", nil) || m["publisher"])}"
    else
      clean_text(Array(m["container-title"]).first || m["publisher"])
    end
  {
    "title"   => clean_text(Array(m["title"]).first),
    "authors" => Array(m["author"]).map { |a| a["family"] ? format_author(a["given"], a["family"]) : clean_text(a["name"]) },
    "venue"   => venue,
    "date"    => date_from_parts(m.dig("issued", "date-parts", 0)),
    "type"    => m["type"] == "posted-content" ? "preprint" : m["type"],
  }
end

def fetch_datacite(doi)
  data = get_json("https://api.datacite.org/dois/#{URI.encode_www_form_component(doi)}", accept: "application/vnd.api+json")
  return nil unless data && data["data"]
  a = data["data"]["attributes"]
  type = a.dig("types", "resourceTypeGeneral").to_s
  publisher = a["publisher"].is_a?(Hash) ? a["publisher"]["name"] : a["publisher"]
  # Prefer a full day-precision date (arXiv only gives the year as "Issued").
  dates = Array(a["dates"]).select { |d| %w[Issued Submitted Available Created].include?(d["dateType"]) }
  date = dates.find { |d| d["dateType"] == "Issued" && d["date"].to_s.length >= 10 } ||
         dates.find { |d| d["date"].to_s.length >= 10 } ||
         dates.find { |d| d["dateType"] == "Issued" }
  venue =
    if doi.start_with?("10.48550/arxiv") then "arXiv preprint"
    elsif type == "Dissertation" || doi.include?("/thesis") then "PhD thesis, #{publisher}"
    else publisher
    end
  {
    "title"   => clean_text(Array(a["titles"]).first&.fetch("title", nil)),
    "authors" => Array(a["creators"]).map { |c| c["familyName"] ? format_author(c["givenName"], c["familyName"]) : clean_text(c["name"]) },
    "venue"   => clean_text(venue),
    "date"    => date ? date_from_parts(date["date"].to_s.split("-")) : date_from_parts([a["publicationYear"]]),
    "type"    => doi.start_with?("10.48550/arxiv") || type == "Preprint" ? "preprint" : type.downcase,
  }
end

def fetch_doi(doi)
  fetch_crossref(doi) || fetch_datacite(doi)
end

def fetch_orcid(orcid)
  data = get_json("https://pub.orcid.org/v3.0/#{orcid}/works")
  abort "Could not reach ORCID; leaving #{OUTPUT_FILE} unchanged." unless data && data["group"]

  data["group"].map do |group|
    w = group["work-summary"].first # ORCID's preferred version of each work
    ids = Array(w.dig("external-ids", "external-id"))
    doi = ids.find { |e| e["external-id-type"] == "doi" }&.dig("external-id-value")
    pd  = w["publication-date"] || {}
    {
      "put_code" => w["put-code"],
      "doi"      => norm_doi(doi),
      "title"    => clean_text(w.dig("title", "title", "value")),
      "venue"    => clean_text(w.dig("journal-title", "value")),
      "date"     => date_from_parts(%w[year month day].map { |k| pd.dig(k, "value") }),
      "type"     => w["type"],
      "url"      => w.dig("url", "value"),
      "authors"  => [],
    }
  end
end

# Author lists for works with no DOI, from ORCID's own record.
def fill_orcid_authors(orcid, works)
  missing = works.select { |w| w["authors"].empty? && w["put_code"] }
  return if missing.empty?
  data = get_json("https://pub.orcid.org/v3.0/#{orcid}/works/#{missing.map { |w| w["put_code"] }.join(",")}")
  return unless data
  Array(data["bulk"]).each do |item|
    work = item["work"] or next
    target = missing.find { |w| w["put_code"] == work["put-code"] } or next
    target["authors"] = Array(work.dig("contributors", "contributor"))
                          .map { |c| c.dig("credit-name", "value") }.compact.map { |n| format_credit_name(n) }
  end
end

# ---------------------------------------------------------------- main

config    = YAML.safe_load(File.read(CONFIG_FILE), aliases: true)
orcid     = config.dig("author", "orcid").to_s[/\d{4}-\d{4}-\d{4}-\d{3}[\dX]/] or abort "No author.orcid found in _config.yml"
overrides = File.exist?(OVERRIDE_FILE) ? (YAML.safe_load(File.read(OVERRIDE_FILE), permitted_classes: [Date]) || {}) : {}

hidden  = Array(overrides["hide"]).map { |h| [norm_doi(h), norm_title(h)] }.flatten.compact.to_set
edits   = (overrides["edit"] || {}).transform_keys { |k| norm_doi(k) }
renames = overrides["rename_authors"] || {}
my_name = overrides["my_name"].to_s.strip
my_family = my_name.split(/\s+/).last

puts "Fetching ORCID works for #{orcid}..."
works = fetch_orcid(orcid)

Array(overrides["add_dois"]).map { |d| norm_doi(d) }.each do |doi|
  works << { "doi" => doi, "authors" => [] } unless works.any? { |w| w["doi"] == doi }
end

works.each do |w|
  next unless w["doi"]
  print "  #{w["doi"]} ... "
  meta = fetch_doi(w["doi"])
  if meta
    meta.each { |k, v| w[k] = v unless v.nil? || v == "" || v == [] }
    puts "ok"
  else
    puts "no metadata found, using ORCID's"
  end
  w["url"] = "https://doi.org/#{w["doi"]}"
end
fill_orcid_authors(orcid, works)

works.reject! { |w| hidden.include?(w["doi"]) || hidden.include?(norm_title(w["title"])) }

# Drop a preprint once a non-preprint with the same title exists.
preprint = ->(w) { w["type"] == "preprint" || w["venue"].to_s =~ /arxiv/i }
published_titles = works.reject(&preprint).map { |w| norm_title(w["title"]) }.to_set
works.reject! { |w| preprint.(w) && published_titles.include?(norm_title(w["title"])) }
works.uniq! { |w| w["doi"] || norm_title(w["title"]) }

# Tidy author names: your own name is always shown the same way, and
# rename_authors in the overrides file fixes anyone else's.
works.each do |w|
  w["authors"] = w["authors"].map do |a|
    if !my_name.empty? && a.split(/\s+/).last == my_family then my_name
    else renames.fetch(a, a)
    end
  end
end

Array(overrides["manual"]).each do |m|
  m = m.transform_keys(&:to_s)
  m["date"] = m["date"].to_s
  m["authors"] = Array(m["authors"])
  works << m
end

works.each do |w|
  (edits[w["doi"]] || {}).each { |k, v| w[k.to_s] = k.to_s == "date" ? v.to_s : v } if w["doi"]
  w["year"] = w["date"].to_s[0, 4]
end
works.sort_by! { |w| w["date"].to_s }.reverse!

out = works.map do |w|
  %w[title authors venue date year doi url note].each_with_object({}) { |k, h| h[k] = w[k] unless w[k].nil? || w[k] == "" }
end

header = <<~TXT
  # GENERATED by _scripts/update_publications.rb from ORCID - do not edit by hand.
  # To change what appears on the publications page, edit _data/publications_overrides.yml.
TXT
File.write(OUTPUT_FILE, header + out.to_yaml(line_width: -1).sub(/\A---\n/, ""), mode: "w:UTF-8")
puts "Wrote #{out.size} publications to _data/publications.yml"
