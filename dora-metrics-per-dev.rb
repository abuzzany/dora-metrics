#!/usr/bin/env ruby
# frozen_string_literal: true

# DORA Metrics — Lead Time for Changes + Deployment Frequency
#   Org-wide analysis with per-repo and per-developer breakdown.
#
# Metrics:
#   Lead Time  = merged_at - first_commit_at
#   Frequency  = total_merged_prs / period_days
#
# Tokens — one per org, falls back to GITHUB_TOKEN:
#   GITHUB_TOKEN_<ORG>=xxx   e.g. GITHUB_TOKEN_MYORG=ghp_xxx
#
# Usage:
#   GITHUB_TOKEN_<ORG1>=xxx GITHUB_TOKEN_<ORG2>=yyy \
#     ruby dora-metrics-per-dev.rb <org1> [org2 ...] [days]
#
# Examples:
#   GITHUB_TOKEN_MYORG=ghp_xxx ruby dora-metrics-per-dev.rb myorg 30
#   GITHUB_TOKEN_ORG1=ghp_xxx GITHUB_TOKEN_ORG2=ghp_yyy \
#     ruby dora-metrics-per-dev.rb org1 org2 30

require 'net/http'
require 'uri'
require 'json'
require 'time'

BASE_URL = 'https://api.github.com'

_args = ARGV.dup
DAYS  = (_args.last =~ /\A\d+\z/ ? _args.pop : '30').to_i
ORGS  = _args

if ORGS.empty?
  warn 'Usage: GITHUB_TOKEN_<ORG>=xxx ruby dora-metrics-per-dev.rb <org1> [org2 ...] [days]'
  exit 1
end

def token_for(owner)
  ENV["GITHUB_TOKEN_#{owner.upcase}"] || ENV['GITHUB_TOKEN'] ||
    abort("Missing token: set GITHUB_TOKEN_#{owner.upcase} or GITHUB_TOKEN")
end

# ─── HTTP ────────────────────────────────────────────────────────────────────

def github_get(path, params = {}, token: $current_token)
  uri = URI("#{BASE_URL}#{path}")
  uri.query = URI.encode_www_form(params) unless params.empty?

  http         = Net::HTTP.new(uri.host, uri.port)
  http.use_ssl = true

  request = Net::HTTP::Get.new(uri)
  request['Authorization']        = "Bearer #{token}"
  request['Accept']               = 'application/vnd.github+json'
  request['X-GitHub-Api-Version'] = '2022-11-28'

  response = http.request(request)

  raise "GitHub API #{response.code} on #{path}: #{response.body}" unless response.is_a?(Net::HTTPSuccess)

  JSON.parse(response.body)
end

def paginate(path, params = {}, &stop_when)
  results = []
  page    = 1

  loop do
    page_params = params.merge(per_page: 100, page: page)
    data        = github_get(path, page_params)
    items       = data.is_a?(Array) ? data : data.values.find { |v| v.is_a?(Array) }

    break if items.nil? || items.empty?

    stop = false
    items.each do |item|
      if stop_when&.call(item)
        stop = true
        break
      end
      results << item
    end

    break if stop || items.size < 100

    page += 1
  end

  results
end

# ─── Helpers ─────────────────────────────────────────────────────────────────

def format_duration(seconds)
  total_minutes = (seconds / 60).floor
  hours         = total_minutes / 60
  minutes       = total_minutes % 60

  hours.zero? ? "#{minutes}m" : "#{hours}h #{minutes}m"
end

def median(arr)
  return 0 if arr.empty?

  sorted = arr.sort
  mid    = sorted.size / 2
  sorted.size.odd? ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2.0
end

def dora_freq_rating(per_day)
  case per_day
  when (1..)                    then { label: 'Elite 🏆', range: '(≥1/día)' }
  when (1.0 / 7..1)             then { label: 'High  ✅', range: '(≥1/semana)' }
  when (1.0 / 30..1.0 / 7)     then { label: 'Medium ⚠️ ', range: '(≥1/mes)' }
  else                               { label: 'Low   🔴', range: '(<1/mes)' }
  end
end

def print_freq(deploys, days, prefix: '  ')
  freq   = deploys / days.to_f
  rating = dora_freq_rating(freq)
  puts "#{prefix}Deploys    : #{deploys}"
  puts "#{prefix}Frecuencia : #{'%.2f' % freq}/día  #{rating[:label]} #{rating[:range]}"
end

def dora_rating(median_hours)
  case median_hours
  when (..1)     then { label: 'Elite 🏆', range: '(<1h)' }
  when (1..24)   then { label: 'High  ✅', range: '(<1d)' }
  when (24..168) then { label: 'Medium ⚠️ ', range: '(<1w)' }
  else                { label: 'Low   🔴', range: '(>1w)' }
  end
end

def print_stats(lead_times, prefix: '  ')
  return puts "#{prefix}Sin datos suficientes." if lead_times.empty?

  avg_secs     = lead_times.sum / lead_times.size.to_f
  median_secs  = median(lead_times)
  min_secs     = lead_times.min
  max_secs     = lead_times.max
  median_hours = median_secs / 3600.0
  rating       = dora_rating(median_hours)

  puts "#{prefix}PRs        : #{lead_times.size}"
  puts "#{prefix}Mediana    : #{format_duration(median_secs)}"
  puts "#{prefix}Promedio   : #{format_duration(avg_secs)}"
  puts "#{prefix}Mínimo     : #{format_duration(min_secs)}"
  puts "#{prefix}Máximo     : #{format_duration(max_secs)}"
  puts "#{prefix}Rating     : #{rating[:label]} #{rating[:range]}"
end

# ─── Core logic ──────────────────────────────────────────────────────────────

def get_org_repos(owner)
  paginate("/orgs/#{owner}/repos", { type: 'all', sort: 'updated' })
    .reject { |r| r['archived'] }
rescue RuntimeError => e
  raise unless e.message.include?('404')

  # fallback: treat owner as a user account
  paginate("/users/#{owner}/repos", { type: 'all', sort: 'updated' })
    .reject { |r| r['archived'] }
end

def get_merged_prs(owner, repo, since)
  paginate(
    "/repos/#{owner}/#{repo}/pulls",
    { state: 'closed', base: 'main', sort: 'updated', direction: 'desc' }
  ) { |pr| pr['merged_at'].nil? ? false : Time.parse(pr['merged_at']) < since }
    .select { |pr| pr['merged_at'] && Time.parse(pr['merged_at']) >= since }
end

def get_first_commit_at(owner, repo, pr_number)
  commits = paginate("/repos/#{owner}/#{repo}/pulls/#{pr_number}/commits")
  return nil if commits.empty?

  commits.map { |c| Time.parse(c.dig('commit', 'author', 'date')) }.min
rescue StandardError
  nil
end

def collect_results_for_repo(owner, repo, since)
  prs = get_merged_prs(owner, repo, since)
  return { results: [], skipped: [], runs: 0 } if prs.empty?

  results = []
  skipped = []

  prs.each do |pr|
    author = pr.dig('user', 'login') || 'unknown'
    next if author.start_with?('dependabot')

    merged_at       = Time.parse(pr['merged_at'])
    first_commit_at = get_first_commit_at(owner, repo, pr['number'])

    unless first_commit_at
      skipped << { sha: pr['number'].to_s, reason: 'sin commits' }
      next
    end

    lead_time_secs = merged_at - first_commit_at

    if lead_time_secs.negative? || lead_time_secs > 30 * 24 * 3600
      skipped << { sha: pr['number'].to_s, reason: 'outlier' }
      next
    end

    results << {
      repo:            repo,
      date:            merged_at.strftime('%Y-%m-%d'),
      pr_number:       pr['number'],
      pr_title:        pr['title'][0, 45],
      author:          author,
      first_commit_at: first_commit_at,
      merged_at:       merged_at,
      lead_time_secs:  lead_time_secs,
      lead_time_human: format_duration(lead_time_secs)
    }
  end

  { results: results, skipped: skipped, runs: prs.size }
end

# ─── Main ────────────────────────────────────────────────────────────────────

since = Time.now - (DAYS * 24 * 60 * 60)

puts
puts "📊 DORA Metrics — #{ORGS.join(', ')} (todos los repos)"
puts "📅 Últimos #{DAYS} días (desde #{since.strftime('%Y-%m-%d')})"
puts

sep  = '─' * 85
sep2 = '─' * 50

all_results    = []
all_skipped    = []
repo_summaries = []

ORGS.each do |owner|
  $current_token = token_for(owner)

  puts "🏢 Organización: #{owner}"
  puts 'Obteniendo repositorios...'
  repos = get_org_repos(owner)
  puts "✓ #{repos.size} repositorios encontrados"
  puts

  repos.each do |repo_data|
    repo = repo_data['name']
    print "  Procesando #{repo}..."

    data = collect_results_for_repo(owner, repo, since)

    if data[:runs].zero?
      puts ' sin PRs mergeados'
      next
    end

    all_results.concat(data[:results])
    all_skipped.concat(data[:skipped])

    repo_summaries << {
      org:     owner,
      name:    repo,
      results: data[:results],
      skipped: data[:skipped],
      runs:    data[:runs]
    }

    puts " #{data[:runs]} PRs mergeados, #{data[:results].size} procesados"
  end

  puts
end

if all_results.empty?
  puts 'No hay suficientes datos para calcular estadísticas.'
  exit 0
end

# ── Resumen por repositorio ───────────────────────────────────────────────────

puts sep
puts "📦 RESUMEN POR REPOSITORIO\n"
puts sep

repo_summaries.each do |rs|
  next if rs[:results].empty?

  puts
  puts "  #{rs[:org]}/#{rs[:name]} (#{rs[:runs]} PRs mergeados, #{rs[:results].size} procesados)"
  puts "  #{sep2}"
  print_freq(rs[:runs], DAYS, prefix: '    ')
  print_stats(rs[:results].map { |r| r[:lead_time_secs] }, prefix: '    ')
end

# ── Tabla individual ──────────────────────────────────────────────────────────

puts
puts sep
puts "#{'Fecha'.ljust(12)}#{'Repo'.ljust(20)}#{'PR'.ljust(7)}#{'Autor'.ljust(18)}#{'Lead Time'.ljust(12)}Título"
puts sep

all_results.sort_by { |r| r[:merged_at] }.reverse.each do |r|
  puts "#{r[:date].ljust(12)}#{r[:repo].ljust(20)}#{"##{r[:pr_number]}".ljust(7)}#{r[:author].ljust(18)}#{r[:lead_time_human].ljust(12)}#{r[:pr_title]}"
end

# ── Resumen global ────────────────────────────────────────────────────────────

puts
puts sep
puts "📈 RESUMEN GLOBAL\n"
total_deploys = repo_summaries.sum { |rs| rs[:runs] }
print_freq(total_deploys, DAYS)
print_stats(all_results.map { |r| r[:lead_time_secs] })
puts sep

# ── Breakdown por usuario ─────────────────────────────────────────────────────

puts
puts sep
puts "👤 BREAKDOWN POR USUARIO\n"
puts sep

by_author = all_results.group_by { |r| r[:author] }

sorted_authors = by_author.sort_by do |_author, prs|
  median(prs.map { |r| r[:lead_time_secs] })
end

sorted_authors.each do |author, prs|
  puts
  puts "  @#{author} (#{prs.size} PR#{'s' if prs.size > 1})"
  puts "  #{sep2}"
  print_freq(prs.size, DAYS, prefix: '    ')
  print_stats(prs.map { |r| r[:lead_time_secs] }, prefix: '    ')

  puts '    PRs:'
  prs.sort_by { |r| r[:merged_at] }.each do |r|
    puts "      #{r[:date]}  #{r[:repo].ljust(18)}  ##{r[:pr_number].to_s.ljust(5)}  #{r[:lead_time_human].ljust(10)}  #{r[:pr_title]}"
  end
end

puts
puts sep

puts
puts '📋 Referencia DORA:'
puts '  Lead Time  — Elite 🏆 <1h  |  High ✅ <1d  |  Medium ⚠️  <1w  |  Low 🔴 >1w'
puts '  Frecuencia — Elite 🏆 ≥1/día  |  High ✅ ≥1/semana  |  Medium ⚠️  ≥1/mes  |  Low 🔴 <1/mes'

if all_skipped.any?
  puts
  puts "⚠️  Commits saltados: #{all_skipped.size}"
  all_skipped.each { |s| puts "  #{s[:sha]} — #{s[:reason]}" }
end

puts
