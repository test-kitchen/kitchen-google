# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

require "socket"

# A scripted HTTP peer for the real SDK. No discovery, Google authentication,
# redirects or outbound proxy. The only socket destination is the listener.
class LoopbackCompute
  attr_reader :requests

  def initialize(responses)
    @responses = responses
    @requests = []
  end

  def run
    TCPServer.open("127.0.0.1", 0) do |listener|
      port = listener.local_address.ip_port
      service = Google::Apis::ComputeV1::ComputeService.new
      service.root_url = "http://127.0.0.1:#{port}/"
      service.request_options.retries = 0
      service.client = Faraday.new(request: { timeout: 2 }) do |connection|
        connection.adapter Class.new(Faraday::Adapter::NetHttp) {
          define_method(:net_http_connection) do |env|
            raise "Non-loopback request" unless env.url.host == "127.0.0.1" && env.url.port == port

            Net::HTTP.new("127.0.0.1", port, nil)
          end
        }
      end

      worker = Thread.new do
        loop do
          peer = listener.accept
          begin
            respond(peer)
          ensure
            peer.close
          end
        end
      end
      yield service
    ensure
      worker&.kill&.join
    end
  end

  private

  def respond(peer)
    method, target = peer.gets.split
    headers = {}
    while (line = peer.gets) != "\r\n"
      key, value = line.split(":", 2)
      headers[key.downcase] = value.strip
    end
    body = peer.read(headers["content-length"].to_i)
    @requests << [method, URI(target), body, headers]
    status, payload = @responses.shift || ["500 Unexpected request", {}]
    json = JSON.generate(payload)
    peer.write("HTTP/1.1 #{status}\r\nContent-Type: application/json\r\n" \
      "Content-Length: #{json.bytesize}\r\nConnection: close\r\n\r\n#{json}")
  end
end
