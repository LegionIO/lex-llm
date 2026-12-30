# frozen_string_literal: true

require 'socket'
require 'timeout'

module SpecSupport
  class StreamEndpoint
    attr_reader :url, :requests

    def initialize(chunks:, delay: 0, stall: false, stall_timeout: 5)
      @chunks = chunks
      @delay = delay
      @stall = stall
      @stall_timeout = stall_timeout
      @requests = []
      @released = Queue.new
      @ready = Queue.new
      @listener = TCPServer.new('127.0.0.1', 0)
      @url = "http://127.0.0.1:#{@listener.addr[1]}"
      if @stall
        @release_timer = Thread.new do
          sleep(@stall_timeout)
          @released << :deadline
        end
      end
      @worker = Thread.new { serve }
    end

    def wait_until_ready(timeout: 5)
      Timeout.timeout(timeout) { @ready.pop }
    end

    def release
      @released << :manual
    end

    def finish(timeout: 5)
      release if @stall
      raise Timeout::Error, 'stream fixture did not finish its exchange' unless @worker.join(timeout)

      @worker.value
    end

    def close
      release if @stall
      @listener&.close
      @worker&.join(1)
      @worker&.kill if @worker&.alive?
      @worker&.join(1)
      @release_timer&.kill
      @release_timer&.join(1)
    end

    private

    def serve
      return unless @listener.wait_readable(@stall_timeout)

      socket = @listener.accept
      request = read_request(socket)
      return if request.nil?

      @requests << request
      body = @chunks.join
      socket.write("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n")
      socket.write(@chunks.first)
      @ready << true
      @released.pop if @stall
      @chunks.drop(1).each do |chunk|
        sleep(@delay) if @delay.positive?
        socket.write(chunk)
      end
    rescue Errno::EPIPE, Errno::ECONNRESET, IOError
      nil
    ensure
      socket&.close
    end

    def read_request(socket)
      return unless socket_ready?(socket)

      request_line = socket.gets
      return if request_line.nil?

      headers = {}
      while socket_ready?(socket) && (line = socket.gets) && line != "\r\n"
        key, value = line.split(':', 2)
        headers[key.downcase] = value.to_s.strip if key
      end
      body_length = headers.fetch('content-length', '0').to_i
      body = if body_length.zero?
               ''
             else
               (socket_ready?(socket) ? socket.read(body_length) : nil)
             end
      {
        method: request_line.split.first,
        path: request_line.split[1],
        headers: headers,
        body: body
      }
    end

    def socket_ready?(socket)
      socket.wait_readable(@stall_timeout)
    end
  end
end
