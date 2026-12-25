#!/usr/bin/env ruby
# frozen_string_literal: true

# tools/pins.rb — Tebakofile → CI glue. Modes:
#   --matrix              the GHA include list: one entry per
#                         (app × platform) leg; each entry carries the
#                         app's runtime line(s) as a JSON list — the
#                         payload bytes are runtime-independent
#                         (pure-language law), so a leg builds ONCE and
#                         smokes against EVERY line the recipe names
#                         (hello-ruby proves 3.3 and 4.0 alike)
#   --engine-matrix       the engine-surface job's include list: one
#                         entry per ci.hosts leg (triplet + runner) —
#                         ONE leg per platform exercises the whole
#                         engine set sequentially
#   --press-matrix        the press-loop job's include list: the cheapest
#                         gnu leg plus macOS arm64 (the press is
#                         host-local; ci.hosts stays the runner SSOT)
#   --musl-matrix         the musl-dispatch job's include list: one entry
#                         per (app × musl triplet) — the apps that declare
#                         musl.platforms, runners from ci.musl_hosts
#                         (tebako#1169's musl-host parity tier)
#   --engine-registries   the factory registry refs (tfs:github:<factory>)
#                         the engine-surface leg configures — the distinct
#                         apps.*.factory set of the apps WITH legs (a
#                         dormant app's factory joins on its platforms
#                         flip), never a hand-written copy
#   --platforms APP       the app's declared leg triplets, space-separated
#                         (the engine surface's per-engine coverage gates)
#   --env APP TRIPLET     the leg's env (KEY=value lines for GITHUB_ENV)
#   --runtimes APP        "<version> <tebako> <release>" per line (the
#                         leg's stage+smoke loop)
#   --engine-version APP  the app's FIRST runtime version — the engine
#                         surface's version-chain pin (spec 07 §10's
#                         first link: TEBAKO_<ENGINE>_VERSION), derived
#                         from the same SSOT the payload legs stage
#   --musl-runtimes APP   the musl leg's stage+smoke loop: the app's
#                         musl.runtimes when the facet carries its own
#                         lines (the gnu-era pins predate the factories'
#                         musl pairs), else the app's runtimes verbatim
#   --payload-args        the publish step's --payload pairs
#   --installer-env C     the installer leg's env for composition C
#                         (lean|fat); the tool pins ride the ordinary
#                         --env call beside it
#   --installer-sources   the installer template fetch list:
#                         "<repo>\t<ref>\t<path>\t<sha256>" per line
#
# Tebakofile is the SSOT; this tool carries no version literals.

require "json"
require "yaml"

# Native windows ruby terminates text-mode lines with CRLF and bash's
# `read` keeps the \r — a tainted field malforms every consumer (the
# release tag becomes "v0.16.23\r" and gh answers "release not found").
$stdout.binmode

RECIPE = YAML.load_file(File.join(__dir__, "..", "Tebakofile")).freeze

# triplet → factory host_id (Platform::HOST_IDS) — asserted identical in
# name form only where the factories agree; a divergence fails loudly.
TRIPLET_HOST = {
  "x86_64-linux-gnu" => "linux-gnu-x86_64",
  "aarch64-linux-gnu" => "linux-gnu-arm64",
  "x86_64-linux-musl" => "linux-musl-x86_64",
  "aarch64-linux-musl" => "linux-musl-arm64",
  "x86_64-macos" => "macos-x86_64",
  "aarch64-macos" => "macos-arm64",
  "x86_64-windows-ucrt" => "windows-ucrt64"
}.freeze

def legs
  RECIPE.fetch("apps").flat_map do |app, spec|
    spec.fetch("platforms").map do |triplet|
      {
        "app" => app,
        "engine" => spec.fetch("engine"),
        "factory" => spec.fetch("factory"),
        "runtimes" => spec.fetch("runtimes"),
        "triplet" => triplet,
        "host_id" => TRIPLET_HOST.fetch(triplet),
        "runner" => RECIPE.fetch("ci").fetch("hosts").fetch(triplet)
      }
    end
  end
end

# The musl tier's legs (tebako#1169): an app's musl.platforms are legs of
# the same app on the musl triplets, runners from ci.musl_hosts — a
# separate set from `legs` so the build matrix and the publish surface
# never see them (the tier is dispatch acceptance, not new payload rows).
def musl_legs
  hosts = RECIPE.fetch("ci").fetch("musl_hosts")
  RECIPE.fetch("apps").flat_map do |app, spec|
    spec.fetch("musl", {}).fetch("platforms", []).map do |triplet|
      {
        "app" => app,
        "engine" => spec.fetch("engine"),
        "factory" => spec.fetch("factory"),
        "triplet" => triplet,
        "host_id" => TRIPLET_HOST.fetch(triplet),
        "runner" => hosts.fetch(triplet)
      }
    end
  end
end

# "<version> <tebako> <release>" per line; a runtime line carrying an
# `owner` facet (the runtime-on-runtime composition — jruby/truffleruby
# on openjdk) appends "<owner_factory> <owner_version> <owner_tebako>
# <owner_release>" so the leg stages the owner line beside it.
def emit_runtime_lines(lines)
  lines.each do |rt|
    fields = [rt.fetch("version"), rt.fetch("tebako"), rt.fetch("release")]
    if (owner = rt["owner"])
      fields += [owner.fetch("factory"), owner.fetch("version"), owner.fetch("tebako"), owner.fetch("release")]
    end
    puts fields.join(" ")
  end
end

def tool_env(triplet)
  host = TRIPLET_HOST.fetch(triplet)
  pins = RECIPE.fetch("tools")
  dig = pins.fetch("sha256").fetch(host)
  suffix = triplet.include?("windows") ? ".exe" : ""
  ver = pins.fetch("release").sub(/^v/, "")
  {
    "TEBAKO_RELEASE" => pins.fetch("release"),
    "TEBAKO_ASSET" => "tebako-#{ver}-#{host}#{suffix}",
    "TEBAKO_SHA256" => dig.fetch("tebako"),
    "TFS_ASSET" => "tfs-#{ver}-#{host}#{suffix}",
    "TFS_SHA256" => dig.fetch("tfs"),
    # The publish verify installs the payload — the dispatcher binary
    # must sit beside the CLI (shims point at it).
    "SHIM_ASSET" => "tebako-shim-#{ver}-#{host}#{suffix}",
    "SHIM_SHA256" => dig.fetch("shim"),
    # tebako-pkg: the trailer-surgery CLI — the installer containers join
    # the signed part set with it (detached .asc per asset), and the lean
    # MSI/pkg stage it as one of the four PATH tools.
    "TPKG_ASSET" => "tebako-pkg-#{ver}-#{host}#{suffix}",
    "TPKG_SHA256" => dig.fetch("pkg")
  }
end

# The SBOM smoke tool (recipe sbom.osv_scanner — the publish job's
# report-only osv-scanner parse proof, the metanorma#168 template shape).
# The upstream release names assets by GOOS_GOARCH; the map covers the
# POSIX tool platforms (the publish job runs macos-arm64). Windows hosts
# never consume the smoke — no keys, never a failure.
def osv_env(host)
  osv = RECIPE.dig("sbom", "osv_scanner")
  return {} unless osv && osv.is_a?(Hash)
  goos_arch = {
    "macos-arm64" => "darwin_arm64", "macos-x86_64" => "darwin_amd64",
    "linux-gnu-x86_64" => "linux_amd64", "linux-gnu-arm64" => "linux_arm64"
  }[host]
  return {} unless goos_arch
  sha = osv.dig("sha256", host) or
    abort("pins: no sbom.osv_scanner.sha256.#{host} pin in Tebakofile")
  {
    "OSV_SCANNER_REPO" => osv.fetch("repo"),
    "OSV_SCANNER_VERSION" => osv.fetch("version"),
    "OSV_SCANNER_ASSET" => "osv-scanner_#{goos_arch}",
    "OSV_SCANNER_SHA256" => sha
  }
end

# The installers block's ref aliases resolve here — never a second
# hand-written copy of a tag the recipe already pins (SSOT).
def installer_source_ref(src)
  case src.fetch("ref")
  when "tools" then RECIPE.fetch("tools").fetch("release")
  when "runtime"
    RECIPE.fetch("apps").fetch(RECIPE.fetch("installers").fetch("app"))
      .fetch("runtimes").first.fetch("release")
  else src.fetch("ref")
  end
end

case ARGV[0]
when "--matrix"
  puts JSON.generate({ "include" => legs })
when "--engine-matrix"
  include = RECIPE.fetch("ci").fetch("hosts").map do |triplet, runner|
    { "triplet" => triplet, "host_id" => TRIPLET_HOST.fetch(triplet), "runner" => runner }
  end
  puts JSON.generate({ "include" => include })
when "--press-matrix"
  # The press-loop arm's legs: the press is host-local (it vendors the
  # closure for the platform it runs on — the docker-build analogy), so
  # the cheapest gnu leg plus the macOS arm64 leg cover the two host
  # classes the stranger walkthrough measures. ci.hosts stays the SSOT.
  %w[x86_64-linux-gnu aarch64-macos].map do |triplet|
    { "triplet" => triplet, "runner" => RECIPE.fetch("ci").fetch("hosts").fetch(triplet) }
  end.then { |include| puts JSON.generate({ "include" => include }) }
when "--musl-matrix"
  puts JSON.generate({ "include" => musl_legs })
when "--engine-registries"
  # The factories of every app WITH legs (an app with an empty platforms
  # list is declared-but-dormant — hello-dotnet pre-publish: its factory
  # registry does not exist yet, and configuring it would make every
  # engine-surface leg's doctor flag the unreadable registry). The
  # dormant app's factory JOINS the list with the same platforms flip
  # that activates its legs.
  RECIPE.fetch("apps").values.select { |spec| spec.fetch("platforms").any? }
    .map { |spec| spec.fetch("factory") }.uniq.each do |factory|
    puts "tfs:github:#{factory}"
  end
when "--platforms"
  # The app's declared leg triplets (space-separated) — the engine
  # surface's per-engine coverage gates read the same SSOT the leg
  # matrix does.
  puts RECIPE.fetch("apps").fetch(ARGV[1]).fetch("platforms").join(" ")
when "--env"
  leg = legs.find { |l| l["app"] == ARGV[1] && l["triplet"] == ARGV[2] }
  if leg.nil?
    # The musl tier's legs are not in `legs` (the build matrix and the
    # publish surface must never see them) — resolve the env from the
    # app's own spec when the triplet is one of its musl.platforms.
    spec = RECIPE.fetch("apps").fetch(ARGV[1])
    spec.fetch("musl", {}).fetch("platforms", []).include?(ARGV[2]) or
      abort("pins: no leg for app=#{ARGV[1]} triplet=#{ARGV[2]}")
    leg = { "app" => ARGV[1], "engine" => spec.fetch("engine"), "factory" => spec.fetch("factory") }
  end
  (tool_env(ARGV[2]).to_a + osv_env(TRIPLET_HOST.fetch(ARGV[2])).to_a + [
    ["APP", leg["app"]], ["ENGINE", leg["engine"]], ["FACTORY_REPO", leg["factory"]],
    ["TRIPLET", ARGV[2]], ["HOST_ID", TRIPLET_HOST.fetch(ARGV[2])],
    ["PKG_VERSION", RECIPE.fetch("version")],
    ["SIGNING_KEYID", RECIPE.dig("signing", "keyid").to_s]
  ]).each { |k, v| puts "#{k}=#{v}" }
when "--runtimes"
  spec = RECIPE.fetch("apps").fetch(ARGV[1])
  emit_runtime_lines(spec.fetch("runtimes"))
when "--engine-version"
  app = ARGV[1] or abort "usage: ruby tools/pins.rb --engine-version APP"
  puts RECIPE.fetch("apps").fetch(app).fetch("runtimes").first.fetch("version")
when "--musl-runtimes"
  spec = RECIPE.fetch("apps").fetch(ARGV[1])
  emit_runtime_lines(spec.fetch("musl", {}).fetch("runtimes", spec.fetch("runtimes")))
when "--payload-args"
  # tebako publish's grammar is --payload <triplet>=<path> (identity rides
  # --name + the manifest); one pair per leg of the named app.
  app = ARGV[1] or abort "usage: ruby tools/pins.rb --payload-args APP"
  legs.select { |l| l["app"] == app }.map do |l|
    "--payload #{l["triplet"]}=out/#{l["triplet"]}/#{app}-#{RECIPE.fetch("version")}-#{l["host_id"]}.tfs"
  end.each { |a| puts a }
when "--installer-env"
  # The installer leg's env (KEY=value lines for GITHUB_ENV), one
  # composition at a time. The tool-asset pins come from the ordinary
  # --env call beside it (hello-ruby × the leg's triplet).
  comp = ARGV[1] or abort "usage: ruby tools/pins.rb --installer-env lean|fat"
  inst = RECIPE.fetch("installers")
  c = inst.fetch("compositions").fetch(comp)
  app = inst.fetch("app")
  rt = RECIPE.fetch("apps").fetch(app).fetch("runtimes").first or
    abort("pins: installers.app #{app} lists no runtime lines (the fat press rides the first)")
  warm = inst.fetch("warm")
  unless warm.all? { |w| w == app }
    abort("pins: installers.warm #{warm.inspect} must stay a subset of the payload set (#{app})")
  end
  [
    ["COMPOSITION", comp],
    ["INSTALL_APP", app],
    ["PRODUCT_NAME", c.fetch("product_name")],
    ["ORG_ID", c.fetch("org_id")],
    ["MANUFACTURER", inst.fetch("manufacturer")],
    ["INSTALL_ROOT", c.fetch("install_root")],
    ["MSI_UPGRADE_CODE", c.fetch("msi_upgrade_code")],
    ["MIN_MACOS", inst.fetch("min_macos")],
    ["BOOTSTRAP_REGISTRY", inst.fetch("registry")],
    ["BOOTSTRAP_PAYLOADS", app],
    ["BOOTSTRAP_WARM", warm.join(" ")],
    # The fat composition presses against the app's FIRST runtime line.
    ["RT_V", rt.fetch("version")],
    ["RT_TEBAKO", rt.fetch("tebako")],
    ["RELEASE_TAG", rt.fetch("release")]
  ].each { |k, v| puts "#{k}=#{v}" }
when "--installer-sources"
  # "<repo>\t<resolved ref>\t<path>\t<sha256>" per line — the fetcher's
  # work list (tools/fetch_installer_sources).
  RECIPE.fetch("installers").fetch("sources").each do |src|
    repo = src.fetch("repo")
    ref = installer_source_ref(src)
    src.fetch("files").each { |path, sha| puts [repo, ref, path, sha].join("\t") }
  end
else
  abort "usage: ruby tools/pins.rb [--matrix | --engine-matrix | --musl-matrix | --engine-registries | --platforms APP | --env APP TRIPLET | --runtimes APP | --engine-version APP | --musl-runtimes APP | --payload-args APP | --installer-env lean|fat | --installer-sources]"
end
