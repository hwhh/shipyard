# Read the canonical group documents from stdin as a JSON array of YAML strings.
# Each file is one direct group. A peer cannot grant access to its own other groups.
require 'json'
require 'yaml'

def repository(value)
  raise unless value.is_a?(String) && value.match?(%r{\A[\w.-]{1,100}/[\w.-]{1,100}\z})
  raise unless (value.split('/') & ['.', '..']).empty?
  value.downcase
end

begin
  own = repository(ARGV.fetch(0))
  files = JSON.parse(STDIN.read)
  raise unless files.is_a?(Array) && !files.empty?
  peers = files.flat_map do |text|
    raise unless text.is_a?(String) && YAML.parse_stream(text).children.size == 1
    group = YAML.safe_load(text, aliases: false)
    raise unless group.is_a?(Array) && !group.empty?
    members = group.map { |value| repository(value) }
    raise unless members.uniq == members
    members.include?(own) ? members - [own] : []
  end
  puts JSON.generate(peers.uniq.sort)
rescue StandardError
  abort 'invalid review group policy'
end
