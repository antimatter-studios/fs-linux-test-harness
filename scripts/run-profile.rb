#!/usr/bin/env ruby
# A strict string-only TOML subset, matching the consumer config's notation.
# Resolution snapshots the preparation script and hashes values, never host paths.
require "digest"
require "base64"
require "json"

begin
  mode, file, arch = ARGV
  case mode
  when "seal"
    digest = Digest::SHA256.new
    names = %w[release]
    names += File.zero?(File.join(file, "release")) ? %w[guest-release] : %w[vmlinuz initrd.img cmdline]
    names.each do |name|
      File.open(File.join(file, name), "rb") do |artifact|
        size = artifact.size
        raise "empty profile boot artifact: #{name}" if size.zero? && name != "release"
        digest << [size].pack("Q>")
        buffer = +""
        digest << buffer while artifact.read(65_536, buffer)
      end
    end
    puts digest.hexdigest
  when "cmdline"
    line = STDIN.read.chomp
    raise "invalid guest kernel command line" unless line.match?(/\A[ -~]+\z/)
    words = line.split.reject { |word| word.start_with?("BOOT_IMAGE=", "initrd=") }
    raise "guest kernel command line has no root=" unless words.any? { |word| word.start_with?("root=") }
    puts words.join(" ")
  when "resolve"
    raise "unsupported architecture #{arch.inspect}" unless %w[x86_64 aarch64].include?(arch)
    sections = {}
    section = nil
    File.readlines(file, encoding: "UTF-8").each_with_index do |line, index|
      where = "#{file}:#{index + 1}"
      line = line.strip
      next if line.empty? || line.start_with?("#")
      if (match = /\A\[([a-z0-9_]+)\]\s*(?:#.*)?\z/.match(line))
        section = match[1]
        raise "#{where}: unknown section [#{section}]" unless %w[profile x86_64 aarch64].include?(section)
        raise "#{where}: duplicate section [#{section}]" if sections.key?(section)
        sections[section] = {}
        next
      end
      match = /\A([a-z_][a-z0-9_]*)\s*=\s*(?:"([^"\\]*)"|'([^']*)')\s*(?:#.*)?\z/.match(line)
      raise "#{where}: expected key = quoted string inside a section" unless match && section
      key, value = match[1], match[2] || match[3]
      raise "#{where}: unknown key #{key}" unless %w[guest release setup setup_sha256 prepare prepare_sha256 modules].include?(key)
      raise "#{where}: duplicate key #{key}" if sections[section].key?(key)
      raise "#{where}: control character in #{key}" if value.match?(/[\x00-\x1f\x7f]/)
      sections[section][key] = value
    end
    raise "#{file}: [profile] is required" unless sections.key?("profile")
    values = sections["profile"].merge(sections.fetch(arch, {}))
    guest = values.fetch("guest", "debian-12")
    release = values.fetch("release", "")
    raise "#{file}: guest must be debian-11, debian-12 or debian-13" unless %w[debian-11 debian-12 debian-13].include?(guest)
    if sections.values.any? { |fields| fields.key?("release") }
      raise "#{file}: release must name an exact kernel release for #{arch}" unless release.match?(/\A[a-zA-Z0-9][a-zA-Z0-9._+\-]{0,127}\z/)
    end
    modules = values.fetch("modules", "").split.sort.uniq
    raise "#{file}: invalid module name" unless modules.all? { |name| name.match?(/\A[a-zA-Z0-9][a-zA-Z0-9_\-]*\z/) }
    # SETUP RUNS IN THE GUEST, PREPARE ON THE HOST. A profile that builds
    # its oracle in a container names both: `prepare` runs before the machine
    # boots and writes what it made where the guest finds it, `setup` installs
    # it there and prepares the guest.
    payloads = {}
    %w[setup prepare].each do |kind|
      script = values.fetch(kind, "")
      checksum = values.fetch("#{kind}_sha256", "")
      bytes = ""
      if script.empty?
        raise "#{file}: #{kind}_sha256 requires #{kind}" unless checksum.empty?
      else
        raise "#{file}: #{kind} must be a relative path inside the profile directory" unless script.match?(/\A[a-zA-Z0-9_.\/-]+\z/) && !script.start_with?("/") && !script.split("/").include?("..")
        root = File.realpath(File.dirname(file))
        path = File.realpath(File.join(root, script))
        raise "#{file}: #{kind} leaves the profile directory" unless path.start_with?(root + "/")
        raise "#{file}: #{kind} exceeds 64 KiB" if File.size(path) > 65_536
        bytes = File.binread(path)
        raise "#{file}: #{kind}_sha256 must be the script's SHA-256" unless checksum.match?(/\A[0-9a-f]{64}\z/)
        raise "#{file}: #{kind}_sha256 mismatch for #{script}" unless Digest::SHA256.hexdigest(bytes) == checksum
      end
      payloads[kind] = bytes
    end
    fingerprint = Digest::SHA256.hexdigest(JSON.generate(["run-profile-v1", arch, guest, release, modules,
                                                         Digest::SHA256.hexdigest(payloads["setup"]),
                                                         Digest::SHA256.hexdigest(payloads["prepare"])]))
    {"guest" => guest, "release" => release, "modules" => modules.join(" "),
     "payload" => Base64.strict_encode64(payloads["setup"]),
     "prepare" => Base64.strict_encode64(payloads["prepare"]),
     "fingerprint" => fingerprint}.each do |key, value|
      puts "#{key}\t#{value}"
    end
  else
    raise "usage: run-profile.rb resolve MANIFEST ARCH | seal DIR | cmdline"
  end
rescue StandardError => e
  warn "run-profile: #{e.message}"
  exit 1
end
