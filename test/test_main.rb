# frozen_string_literal: true

# ─── Coverage (must start before loading main.rb) ─────────────────────────────
unless defined?(Coverage) && Coverage.running?
  require 'coverage'
  Coverage.start
end

# ─── Dependencies ─────────────────────────────────────────────────────────────
require 'rspec'
require 'rspec/core/formatters/base_formatter'
require 'open3'
require 'fileutils'
require 'tmpdir'
require 'stringio'

MAIN_RB      = File.expand_path('../main.rb', __dir__)
PROJECT_ROOT = File.dirname(MAIN_RB)

# ─── Color stubs ──────────────────────────────────────────────────────────────
# main.rb uses String#red/#green/#yellow/#blue from the `colored` gem. When the
# gem is not installed (bare test environment) fall back to identity methods so
# assertions work on plain text. The same stub is injected into spawned
# processes via `-I` so ENV-level tests don't depend on the gem either.
COLOR_METHODS = %i[red green yellow blue].freeze
COLORED_STUB_SRC = <<~RUBY
  class String
    #{COLOR_METHODS.map { |m| "def #{m}; self; end" }.join("\n  ")}
  end
RUBY

require MAIN_RB

COLOR_METHODS.each do |m|
  String.send(:define_method, m) { self } unless String.method_defined?(m)
end

class ReadableFormatter < RSpec::Core::Formatters::BaseFormatter
  RSpec::Core::Formatters.register(
    self,
    :example_group_started,
    :example_group_finished,
    :example_passed,
    :example_failed,
    :example_pending,
    :dump_summary
  )

  PASS  = "\e[32;1m[ PASS ]\e[0m"
  FAIL  = "\e[31;1m[ FAIL ]\e[0m"
  ERROR = "\e[31;1m[ERROR ]\e[0m"
  SKIP  = "\e[33;1m[ SKIP ]\e[0m"

  DIVIDER     = "\e[90m#{'─' * 72}\e[0m"
  DIVIDER_FAT = "\e[90m#{'═' * 72}\e[0m"

  def initialize(output)
    super
    @depth    = 0
    @failures = []
    @counts   = { passed: 0, failed: 0, pending: 0 }
  end

  # Top-level describe groups cycle through distinct colors
  GROUP_COLORS = [
    "\e[34;1m",  # bold blue
    "\e[35;1m",  # bold magenta
    "\e[36;1m",  # bold cyan
    "\e[33;1m",  # bold yellow
  ].freeze

  def example_group_started(notification)
    group = notification.group
    if group.parent_groups.size <= 1
      output.puts if @depth.zero?
      color = GROUP_COLORS[@depth % GROUP_COLORS.size]
      output.puts "  #{color}#{group.description}\e[0m"
    else
      output.puts "    #{'  ' * (@depth - 1)}\e[90m▸ \e[0m\e[37m#{group.description}\e[0m"
    end
    @depth += 1
  end

  def example_group_finished(_notification)
    @depth -= 1 if @depth > 0
  end

  def example_passed(notification)
    @counts[:passed] += 1
    print_example(PASS, notification.example)
  end

  def example_failed(notification)
    @counts[:failed] += 1
    ex    = notification.example
    exc   = ex.execution_result.exception
    badge = exc.is_a?(RSpec::Expectations::ExpectationNotMetError) ? FAIL : ERROR
    print_example(badge, ex)
    @failures << notification
  end

  def example_pending(notification)
    @counts[:pending] += 1
    ex = notification.example
    output.puts "    #{'  ' * [0, @depth - 1].max}#{SKIP}  #{ex.description}"
  end

  def dump_summary(notification)
    output.puts
    output.puts DIVIDER_FAT

    unless @failures.empty?
      output.puts "\n  \e[1;31mFailures:\e[0m\n"
      @failures.each_with_index do |n, i|
        ex  = n.example
        exc = ex.execution_result.exception
        output.puts "  \e[1m#{i + 1}) #{ex.full_description}\e[0m"
        exc.message.lines.first(6).each do |line|
          output.puts "     \e[31m#{line.rstrip}\e[0m"
        end
        output.puts "     \e[90m# #{ex.location}\e[0m"
        output.puts
      end
      output.puts DIVIDER
    end

    t   = notification.examples.size
    p   = @counts[:passed]
    f   = @counts[:failed]
    s   = @counts[:pending]
    sec = format('%.3fs', notification.duration)

    parts = ["\e[32m#{p} passed\e[0m"]
    parts << "\e[31m#{f} failed\e[0m"  if f > 0
    parts << "\e[33m#{s} pending\e[0m" if s > 0

    overall = f.zero? ? "\e[32;1m✔  All #{t} tests passed\e[0m" : "\e[31;1m✖  #{f} of #{t} tests failed\e[0m"
    output.puts "\n  #{overall}"
    output.puts "  #{parts.join('  |  ')}  \e[90m(#{sec})\e[0m"
    output.puts DIVIDER_FAT
  end

  private

  def print_example(badge, example)
    indent = '  ' * [0, @depth - 1].max
    time   = format('%.3fs', example.execution_result.run_time)
    output.puts "    #{indent}#{badge}  #{example.description}  \e[90m(#{time})\e[0m"
  end
end


# ─── Helpers ──────────────────────────────────────────────────────────────────

URL_ENV_KEYS = %w[
  AC_CHECK_NETWORK_GITHUB_APPCIRCLE
  AC_CHECK_NETWORK_RUBYGEMS
  AC_CHECK_NETWORK_INDEX_RUBYGEMS
  AC_CHECK_NETWORK_SERVICES_GRADLE_ORG
  AC_CHECK_NETWORK_DL_GOOGLE_COM_ANDROID_REPOSITORY
  AC_CHECK_NETWORK_DL_SSL_GOOGLE_COM_ANDROID_REPOSITORY
  AC_CHECK_NETWORK_MAVEN_GOOGLE_COM
  AC_CHECK_NETWORK_REPO1_MAVEN_ORG_MAVEN2
  AC_CHECK_NETWORK_CDCOAPODS_ORG
  AC_CHECK_NETWORK_GITHUB_COCOAPODS_SPECS
  AC_CHECK_NETWORK_FIREBASEAPPDISTRIBUTION_GOOGLEAPIS_COM
].freeze

ALL_ENV_KEYS = (URL_ENV_KEYS + %w[
  AC_CHECK_NETWORK_EXTRA_URL_PARAMETERS
  AC_CHECK_CONNECTION_TIMEOUT
  AC_CHECK_CONNECTION_MAX_TIMEOUT
]).freeze

# Capture everything written to $stdout inside the block. SystemExit is
# re-raised after $stdout is restored so callers can still assert on it.
def capture_stdout
  original = $stdout
  $stdout = StringIO.new
  yield
  $stdout.string
ensure
  captured = $stdout
  $stdout = original
  @last_stdout = captured.string if captured.is_a?(StringIO)
end

# Run the block with the given component ENV vars; every other component var
# is cleared and the original ENV is restored afterwards.
def with_env(vars = {})
  saved = ALL_ENV_KEYS.to_h { |k| [k, ENV[k]] }
  ALL_ENV_KEYS.each { |k| ENV.delete(k) }
  vars.each { |k, v| ENV[k] = v }
  yield
ensure
  saved.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
end

def fake_status(code)
  double('Process::Status', exitstatus: code)
end

# Spawn main.rb as a separate process. Never reaches the network: callers only
# use ENV combinations that exit before any curl call is made.
def run_main(env)
  Dir.mktmpdir('ac_check_net_stub') do |stub_dir|
    File.write(File.join(stub_dir, 'colored.rb'), COLORED_STUB_SRC)
    clean_env = ALL_ENV_KEYS.to_h { |k| [k, nil] }.merge(env)
    Open3.capture3(clean_env, "ruby -I #{stub_dir} #{MAIN_RB}", chdir: stub_dir)
  end
end

# ─── Specs ────────────────────────────────────────────────────────────────────

RSpec.describe 'abort_with_message' do
  it 'prints each line with the @@[error] prefix and exits 1' do
    expect do
      capture_stdout { abort_with_message("first\nsecond") }
    end.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
    expect(@last_stdout).to include('@@[error] first')
    expect(@last_stdout).to include('@@[error] second')
  end

  it 'still exits 1 and prints nothing for a nil message' do
    expect do
      capture_stdout { abort_with_message(nil) }
    end.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
    expect(@last_stdout).to eq('')
  end
end

RSpec.describe 'get_env_variable' do
  it 'returns the value when set' do
    with_env('AC_CHECK_CONNECTION_TIMEOUT' => '5') do
      expect(get_env_variable('AC_CHECK_CONNECTION_TIMEOUT')).to eq('5')
    end
  end

  it 'returns nil when missing' do
    with_env { expect(get_env_variable('AC_CHECK_CONNECTION_TIMEOUT')).to be_nil }
  end

  it 'returns nil when empty or whitespace-only' do
    with_env('AC_CHECK_CONNECTION_TIMEOUT' => '') do
      expect(get_env_variable('AC_CHECK_CONNECTION_TIMEOUT')).to be_nil
    end
    with_env('AC_CHECK_CONNECTION_TIMEOUT' => '   ') do
      expect(get_env_variable('AC_CHECK_CONNECTION_TIMEOUT')).to be_nil
    end
  end
end

RSpec.describe 'run_command' do
  it 'prints the shell-escaped command and returns stdout + exit status' do
    args = ['curl', '-s', 'https://example.com/a b']
    expect(Open3).to receive(:capture3).with(*args).and_return(['out', '', fake_status(0)])
    result = nil
    out = capture_stdout { result = run_command(args) }
    expect(out).to include('@@[command] curl -s https://example.com/a\\ b')
    expect(result).to eq(stdout: 'out', status: 0)
  end

  it 'returns the non-zero exit status on failure' do
    expect(Open3).to receive(:capture3).and_return(['', 'boom', fake_status(6)])
    result = nil
    capture_stdout { result = run_command(%w[curl -s https://unreachable.invalid]) }
    expect(result).to eq(stdout: '', status: 6)
  end

  it 'prints an empty command for empty args' do
    expect(Open3).to receive(:capture3).with(no_args).and_return(['', '', fake_status(0)])
    out = capture_stdout { run_command([]) }
    expect(out.strip).to end_with('@@[command]')
  end
end

RSpec.describe 'safe_read' do
  it 'reads an existing file' do
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'f.txt')
      File.write(path, 'hello')
      expect(safe_read(path)).to eq('hello')
    end
  end

  it 'replaces invalid UTF-8 bytes with ?' do
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'bad.txt')
      File.binwrite(path, "ok\xFFend".b)
      expect(safe_read(path)).to eq('ok?end')
    end
  end

  it 'returns an empty string for nil or a missing path' do
    expect(safe_read(nil)).to eq('')
    Dir.mktmpdir { |dir| expect(safe_read(File.join(dir, 'missing.txt'))).to eq('') }
  end
end

RSpec.describe 'snippet' do
  it 'returns stripped text under the limit' do
    expect(snippet("  hello  \n", 10)).to eq('hello')
  end

  it 'truncates text over the limit' do
    expect(snippet('abcdefghij', 4)).to eq("abcd\n(truncated)")
  end

  it 'returns an empty string for nil or blank input' do
    expect(snippet(nil, 10)).to eq('')
    expect(snippet("  \n ", 10)).to eq('')
  end
end

RSpec.describe 'pick_headers' do
  it 'keeps the status line and the known headers (case-insensitive)' do
    raw = "HTTP/2 404\r\nServer: nginx\r\nX-Other: 1\r\nContent-Type: text/html\r\n" \
          "content-length: 12\r\nCache-Control: no-cache\r\n"
    expect(pick_headers(raw)).to eq(
      "HTTP/2 404\nServer: nginx\nContent-Type: text/html\ncontent-length: 12\nCache-Control: no-cache"
    )
  end

  it 'returns only the status line when no known headers exist' do
    expect(pick_headers("HTTP/1.1 500\nX-Foo: bar")).to eq('HTTP/1.1 500')
  end

  it 'returns an empty string for nil or empty input' do
    expect(pick_headers(nil)).to eq('')
    expect(pick_headers('')).to eq('')
  end
end

RSpec.describe 'label_for' do
  {
    '200' => ['HTTP response is 200', :green],
    '301' => ['Redirect — HTTP response is 301', :yellow],
    '404' => ['Client error — HTTP response is 404', :red],
    '503' => ['Server error — HTTP response is 503', :red],
    '000' => ['Connection/timeout error', :red],
    '102' => ['Unexpected — HTTP response is 102', :red]
  }.each do |code, expected|
    it "labels #{code}" do
      expect(label_for(code)).to eq(expected)
    end
  end

  it 'treats nil as unexpected' do
    expect(label_for(nil)).to eq(['Unexpected — HTTP response is ', :red])
  end
end

RSpec.describe 'classify' do
  it 'returns success for 2xx' do
    expect(classify('204', 0)).to eq([:success, 'success'])
  end

  it 'returns warn for 3xx' do
    expect(classify('302', 0)).to eq([:warn, 'redirect'])
  end

  it 'returns fail for 4xx, 5xx and unexpected codes' do
    expect(classify('404', 0)).to eq([:fail, 'client error'])
    expect(classify('500', 0)).to eq([:fail, 'server error'])
    expect(classify('101', 0)).to eq([:fail, 'unexpected'])
  end

  it 'returns transport error for non-zero exit or 000' do
    expect(classify('200', 28)).to eq([:fail, 'transport error (exit 28)'])
    expect(classify('000', 0)).to eq([:fail, 'transport error (exit 0)'])
    expect(classify(nil, 6)).to eq([:fail, 'transport error (exit 6)'])
  end

  it 'raises with context when code is nil and curl succeeded' do
    expect { classify(nil, 0) }.to raise_error(ArgumentError, /HTTP code is nil \(exit 0\)/)
  end
end

RSpec.describe 'section' do
  it 'prints a divider followed by the text' do
    out = capture_stdout { section('body') }
    expect(out).to eq("#{DIVIDER}\nbody\n")
  end

  it 'prints nothing for nil or empty text' do
    expect(capture_stdout { section(nil) }).to eq('')
    expect(capture_stdout { section('') }).to eq('')
  end
end

RSpec.describe 'print_result' do
  let(:base) do
    { url: 'https://example.com', exit_code: 0, effective_url: 'https://example.com',
      time_total: '0.1', connect_timeout: 8, max_time: 20 }
  end

  it 'prints a short success block for 2xx without explanation' do
    expect(self).not_to receive(:get_better_explanation)
    out = capture_stdout do
      print_result(**base, code: '200', is_2xx: true, headers: 'HTTP/2 200', body: '', severity: :success)
    end
    expect(out).to include('Checking: https://example.com')
    expect(out).to include('HTTP response is 200')
    expect(out).to include('Result: SUCCESS')
    expect(out).not_to include('HTTP/2 200')
    expect(out).to end_with("#{DIVIDER_CURL}\n\n")
  end

  it 'prints explanation, headers and body for non-2xx' do
    out = capture_stdout do
      print_result(**base, code: '404', is_2xx: false, headers: 'HTTP/2 404',
                           body: 'not here', severity: :fail)
    end
    expect(out).to include('Result: FAIL')
    expect(out).to include('Curl exit 0: Successful completion')
    expect(out).to include('HTTP 404: Not Found')
    expect(out).to include("#{DIVIDER}\nHTTP/2 404")
    expect(out).to include("#{DIVIDER}\nnot here")
  end

  it 'skips header/body sections when they are empty' do
    out = capture_stdout do
      print_result(**base, code: '000', is_2xx: false, exit_code: 6, headers: '', body: nil, severity: :fail)
    end
    expect(out).to include('Connection/timeout error')
    expect(out.lines.map(&:chomp)).not_to include(DIVIDER)
  end

  it 'propagates the error branch of get_better_explanation for a nil code' do
    expect do
      capture_stdout do
        print_result(**base, code: nil, is_2xx: false, headers: '', body: '', severity: :fail)
      end
    end.to raise_error(ArgumentError, /HTTP code is nil/)
  end
end

RSpec.describe 'http_status_message' do
  it 'humanises known status codes' do
    expect(http_status_message(200)).to eq('OK')
    expect(http_status_message(404)).to eq('Not Found')
    expect(http_status_message('301')).to eq('Moved Permanently')
    expect(http_status_message(500)).to eq('Internal Server Error')
  end

  it 'returns a fallback for unknown or nil codes' do
    expect(http_status_message(999)).to eq('Unexpected response.')
    expect(http_status_message(nil)).to eq('Unexpected response.')
  end
end

RSpec.describe 'get_better_explanation' do
  it 'explains a max-time timeout' do
    msg = get_better_explanation('000', 28, '20.0', 8, 20, '')
    expect(msg).to eq('Curl exit 28: Operation timed out after reaching the maximum time limit (20s).')
  end

  it 'explains a connect timeout' do
    msg = get_better_explanation('000', 28, '8.5', 8, 20, '')
    expect(msg).to eq('Curl exit 28: Connection could not be established within 8s.')
  end

  it 'explains a generic timeout' do
    expect(get_better_explanation('000', 28, '1.0', 8, 20, '')).to eq('Curl exit 28: Operation timed out.')
  end

  it 'includes the curl message, total time and HTTP explanation' do
    msg = get_better_explanation('503', 0, '1.5', 8, 20, '')
    expect(msg).to eq("Curl exit 0: Successful completion\nTotal time: 1.500s\nHTTP 503: Service Unavailable")
  end

  it 'explains a 2xx code returned alongside a curl error' do
    expect(get_better_explanation('200', 23, '', 8, 20, '')).to eq("Curl exit 23: Write error\nHTTP 200: OK")
  end

  it 'appends the redirect target for 3xx' do
    msg = get_better_explanation('301', 0, '', 8, 20, 'https://example.com/new')
    expect(msg).to eq("Curl exit 0: Successful completion\nHTTP 301: Moved Permanently -> https://example.com/new")
  end

  it 'falls back for unknown curl exit codes and omits empty time' do
    expect(get_better_explanation('000', 999, nil, 8, 20, nil)).to eq('Curl exit 999: Unknown exit code')
  end

  it 'raises with context for a nil HTTP code' do
    expect { get_better_explanation(nil, 6, '', 8, 20, '') }
      .to raise_error(ArgumentError, /HTTP code is nil \(exit 6\)/)
  end
end

RSpec.describe 'check_endpoint' do
  around do |ex|
    Dir.mktmpdir('ac_check_net') { |dir| Dir.chdir(dir) { ex.run } }
  end

  let(:body_file) { "curl_body_#{Process.pid}.txt" }
  let(:head_file) { "curl_head_#{Process.pid}.txt" }

  def expected_args(url)
    ['curl', '-s', '-o', body_file, '-D', head_file, '-w', METRICS_FMT,
     '--connect-timeout', '8', '--max-time', '20', url]
  end

  it 'composes the curl command and returns success for 2xx' do
    url = 'https://example.com'
    expect(self).to receive(:run_command).with(expected_args(url)) do
      File.write(head_file, "HTTP/2 200\nserver: test\n")
      File.write(body_file, 'ok')
      { stdout: '{"code":"200","effective_url":"https://example.com","time_total":"0.1"}', status: 0 }
    end
    result = nil
    out = capture_stdout { result = check_endpoint(url, 8, 20) }
    expect(result).to eq(code: '200', severity: :success, reason: 'success')
    expect(out).to include('Result: SUCCESS')
    expect(File.exist?(body_file)).to be(false)
    expect(File.exist?(head_file)).to be(false)
  end

  it 'logs headers and body snippet for a 4xx response' do
    expect(self).to receive(:run_command) do
      File.write(head_file, "HTTP/2 404\nX-Skip: 1\ncontent-type: text/plain\n")
      File.write(body_file, 'missing page')
      { stdout: '{"code":"404","effective_url":"https://example.com/x","time_total":"0.2"}', status: 0 }
    end
    result = nil
    out = capture_stdout { result = check_endpoint('https://example.com/x', 8, 20) }
    expect(result).to eq(code: '404', severity: :fail, reason: 'client error')
    expect(out).to include("HTTP/2 404\ncontent-type: text/plain")
    expect(out).not_to include('X-Skip')
    expect(out).to include('missing page')
  end

  it 'treats empty / unparsable curl output as 000 transport error' do
    expect(self).to receive(:run_command).and_return(stdout: '', status: 6)
    result = nil
    out = capture_stdout { result = check_endpoint('https://unreachable.invalid', 8, 20) }
    expect(result).to eq(code: '000', severity: :fail, reason: 'transport error (exit 6)')
    expect(out).to include('Curl exit 6: Could not resolve host')
  end
end

RSpec.describe 'addresses_from_env' do
  it 'returns URLs whose flag is exactly "true", in map order' do
    with_env('AC_CHECK_NETWORK_RUBYGEMS' => 'true',
             'AC_CHECK_NETWORK_GITHUB_APPCIRCLE' => 'true',
             'AC_CHECK_NETWORK_SERVICES_GRADLE_ORG' => 'false',
             'AC_CHECK_NETWORK_MAVEN_GOOGLE_COM' => 'TRUE') do
      expect(addresses_from_env).to eq(['https://github.com/appcircleio/', 'https://rubygems.org'])
    end
  end

  it 'appends extra URLs, stripping whitespace and dropping empties' do
    with_env('AC_CHECK_NETWORK_RUBYGEMS' => 'true',
             'AC_CHECK_NETWORK_EXTRA_URL_PARAMETERS' => ' https://a.example , ,https://b.example,') do
      expect(addresses_from_env).to eq(%w[https://rubygems.org https://a.example https://b.example])
    end
  end

  it 'returns an empty list when nothing is set or extras are empty' do
    with_env { expect(addresses_from_env).to eq([]) }
    with_env('AC_CHECK_NETWORK_EXTRA_URL_PARAMETERS' => '') { expect(addresses_from_env).to eq([]) }
  end
end

RSpec.describe 'get_timeouts' do
  it 'uses defaults when ENV is missing' do
    result = nil
    out = capture_stdout { with_env { result = get_timeouts } }
    expect(result).to eq([8, 20])
    expect(out).to include('Using connection timeout: 8 seconds')
    expect(out).to include('Using max time: 20 seconds')
  end

  it 'uses provided integer values' do
    result = nil
    capture_stdout do
      with_env('AC_CHECK_CONNECTION_TIMEOUT' => '3', 'AC_CHECK_CONNECTION_MAX_TIMEOUT' => '9') { result = get_timeouts }
    end
    expect(result).to eq([3, 9])
  end

  it 'falls back to defaults for non-integer values' do
    result = nil
    capture_stdout do
      with_env('AC_CHECK_CONNECTION_TIMEOUT' => 'abc', 'AC_CHECK_CONNECTION_MAX_TIMEOUT' => '1.5') { result = get_timeouts }
    end
    expect(result).to eq([8, 20])
  end

  it 'resets to defaults for non-positive values' do
    result = nil
    out = capture_stdout do
      with_env('AC_CHECK_CONNECTION_TIMEOUT' => '0', 'AC_CHECK_CONNECTION_MAX_TIMEOUT' => '-1') { result = get_timeouts }
    end
    expect(result).to eq([8, 20])
    expect(out).to include('should have a positive value')
  end

  it 'aborts when max time is lower than connect timeout' do
    expect do
      capture_stdout do
        with_env('AC_CHECK_CONNECTION_TIMEOUT' => '10', 'AC_CHECK_CONNECTION_MAX_TIMEOUT' => '5') { get_timeouts }
      end
    end.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
    expect(@last_stdout).to include('@@[error] ERR: Max Timeout Value must be greater than Connect Timeout Value')
  end
end

RSpec.describe 'main' do
  it 'exits 0 when no URLs are configured' do
    expect(self).not_to receive(:check_endpoint)
    expect do
      capture_stdout { with_env { main } }
    end.to raise_error(SystemExit) { |e| expect(e.status).to eq(0) }
    expect(@last_stdout).to include("There aren't any URLs given to the component, exiting.")
  end

  it 'completes without exiting when every URL succeeds or warns' do
    expect(self).to receive(:check_endpoint).with('https://rubygems.org', 8, 20)
                                            .and_return(code: '200', severity: :success, reason: 'success')
    expect(self).to receive(:check_endpoint).with('https://a.example', 8, 20)
                                            .and_return(code: '301', severity: :warn, reason: 'redirect')
    expect do
      capture_stdout do
        with_env('AC_CHECK_NETWORK_RUBYGEMS' => 'true',
                 'AC_CHECK_NETWORK_EXTRA_URL_PARAMETERS' => 'https://a.example') { main }
      end
    end.not_to raise_error
  end

  it 'aborts listing every failed URL' do
    allow(self).to receive(:check_endpoint) do |url, _c, _m|
      url == 'https://ok.example' ? { code: '200', severity: :success, reason: 'success' }
                                  : { code: '000', severity: :fail, reason: 'transport error (exit 6)' }
    end
    expect do
      capture_stdout do
        with_env('AC_CHECK_NETWORK_EXTRA_URL_PARAMETERS' => 'https://ok.example,https://bad.example') { main }
      end
    end.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
    expect(@last_stdout).to include('@@[error] These URLs failed:')
    expect(@last_stdout).to include('@@[error] https://bad.example — 000 (transport error (exit 6))')
    expect(@last_stdout).not_to include('https://ok.example —')
  end
end

# No ENV variable is required by this component; these spawn the real script
# to verify the top-level guard and ENV handling end-to-end, using only ENV
# combinations that exit before any network call.
RSpec.describe 'ENV validation (spawned process)' do
  it 'exits 0 when no URL flag is set' do
    out, _err, status = run_main({})
    expect(status.exitstatus).to eq(0)
    expect(out).to include("There aren't any URLs given to the component, exiting.")
  end

  it 'exits 0 when URL flags are empty strings' do
    out, _err, status = run_main(URL_ENV_KEYS.to_h { |k| [k, ''] }.merge('AC_CHECK_NETWORK_EXTRA_URL_PARAMETERS' => ''))
    expect(status.exitstatus).to eq(0)
    expect(out).to include("There aren't any URLs given to the component, exiting.")
  end

  it 'exits non-zero when max timeout is lower than connect timeout' do
    out, _err, status = run_main('AC_CHECK_CONNECTION_TIMEOUT' => '10',
                                 'AC_CHECK_CONNECTION_MAX_TIMEOUT' => '5',
                                 'AC_CHECK_NETWORK_EXTRA_URL_PARAMETERS' => 'https://never.called.invalid')
    expect(status.exitstatus).not_to eq(0)
    expect(out).to include('ERR: Max Timeout Value must be greater than Connect Timeout Value')
  end

  it 'does not run main when required as a library' do
    Dir.mktmpdir('ac_check_net_stub') do |stub_dir|
      File.write(File.join(stub_dir, 'colored.rb'), COLORED_STUB_SRC)
      out, _err, status = Open3.capture3(
        ALL_ENV_KEYS.to_h { |k| [k, nil] },
        'ruby', '-I', stub_dir, '-e', "require #{MAIN_RB.dump}; puts 'loaded'"
      )
      expect(status.exitstatus).to eq(0)
      expect(out.strip).to eq('loaded')
    end
  end
end

# ─── Coverage Report ──────────────────────────────────────────────────────────
def print_coverage_report
  return unless defined?(Coverage) && Coverage.running?

  result = begin
    Coverage.result(stop: false, clear: false)
  rescue ArgumentError
    Coverage.result
  end

  main_path = result.keys.find { |p| p&.end_with?('main.rb') }
  return puts("\nCoverage: main.rb not found in results") unless main_path

  data      = result[main_path]
  lines     = data.each_with_index.reject { |c, _| c.nil? }
  total     = lines.size
  covered   = lines.count { |c, _| c.to_i > 0 }
  pct       = total.positive? ? (covered * 100.0 / total).round(1) : 100.0
  uncovered = lines.select { |c, _| c.to_i == 0 }.map { |_, i| i + 1 }

  color = pct == 100 ? "\e[32;1m" : pct >= 80 ? "\e[33m" : "\e[31m"
  bar_filled = (pct / 5).round
  bar = "\e[32m" + '█' * bar_filled + "\e[90m" + '░' * (20 - bar_filled) + "\e[0m"

  puts "\n\e[90m#{'═' * 72}\e[0m"
  puts '  Coverage Report'
  puts "\e[90m#{'─' * 72}\e[0m"
  puts "  main.rb  #{bar}  #{color}#{pct}%\e[0m  (#{covered}/#{total} lines)"
  if uncovered.any? && uncovered.size <= 20
    puts "  Uncovered lines: \e[90m#{uncovered.join(', ')}\e[0m"
  elsif uncovered.any?
    puts "  Uncovered lines: \e[90m#{uncovered.first(15).join(', ')} … (+#{uncovered.size - 15} more)\e[0m"
  end
  puts "\e[90m#{'═' * 72}\e[0m"
end

# ─── Runner ───────────────────────────────────────────────────────────────────
if __FILE__ == $PROGRAM_NAME
  RSpec.configure do |config|
    config.add_formatter ReadableFormatter
    config.color        = true
    config.order        = :defined
  end

  exit_code = RSpec::Core::Runner.run(['--order', 'defined'])
  print_coverage_report
  exit exit_code
end
