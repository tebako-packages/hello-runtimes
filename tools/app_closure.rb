#!/usr/bin/env ruby
# frozen_string_literal: true

# app_closure.rb — print one app's hashed closure rows (the SBOM lane's
# input of record, replicating the metanorma#168 feedstock template).
#
#   ruby tools/app_closure.rb APP VERSION
#
# The closure grammar is the sbom verb's (spec 15 §8): `<artifact>
# <sha256>` rows, --ecosystem generic. The identity of an input is its
# sha256 hex:
#   - pure-language apps: one row for the app's own source tree (the
#     relative paths + bytes of every file under apps/<app>/);
#   - node apps carrying a package-lock.json: one row per locked package
#     (the sha256 of the package entry's canonical JSON) plus the app's
#     own source tree row.
# Deterministic: sorted walks, no timestamps.

require "digest"
require "json"
require "yaml"

app, version = ARGV
abort "usage: ruby tools/app_closure.rb APP VERSION" unless app && version

root = File.expand_path("..", __dir__)
recipe = YAML.load_file(File.join(root, "Tebakofile"))
recipe.fetch("apps").fetch(app)
app_dir = File.join(root, "apps", app)

rows = []

lock = File.join(app_dir, "package-lock.json")
if File.file?(lock)
  data = JSON.parse(File.read(lock))
  (data["packages"] || {}).each do |path, entry|
    next if path.empty? || !entry.is_a?(Hash)
    name = entry["name"] || path.sub(%r{.*node_modules/}, "")
    ver = entry["version"]
    next unless ver
    digest = Digest::SHA256.hexdigest(JSON.generate(entry.sort.to_h))
    rows << "#{name}-#{ver} #{digest}"
  end
end

digest = Digest::SHA256.new
Dir.glob(File.join(app_dir, "**", "*"), File::FNM_DOTMATCH).select { |f| File.file?(f) }.sort.each do |f|
  rel = f.delete_prefix("#{app_dir}/")
  next if rel.start_with?("../")
  digest << rel << "\0" << File.binread(f) << "\0"
end
rows << "#{app}-#{version} #{digest.hexdigest}"

puts rows.uniq
