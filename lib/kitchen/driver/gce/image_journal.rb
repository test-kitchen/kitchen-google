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

require "fileutils" unless defined?(FileUtils)
require "json" unless defined?(JSON)
require "tempfile" unless defined?(Tempfile)

module Kitchen
  module Driver
    class Gce < Kitchen::Driver::Base
      # Kitchen does not write driver state after publish. Keep an atomic
      # checkpoint per source and serialise publication with driver cleanup.
      class ImageJournal
        def initialize(root, request_id)
          @dir = File.join(root, ".kitchen", "gce-images")
          @path = File.join(@dir, "#{request_id}.json")
        end

        def synchronise
          FileUtils.mkdir_p(@dir, mode: 0o700)
          File.open("#{@path}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
            raise UserError, "A GCE image action is in progress" unless lock.flock(File::LOCK_EX | File::LOCK_NB)

            @data = File.exist?(@path) ? JSON.parse(File.read(@path)) : {}
            yield @data
          end
        end

        def save(fields)
          @data.merge!(fields)
          Tempfile.create("image", @dir) do |file|
            file.write(JSON.generate(@data))
            file.fsync
            file.close
            File.rename(file.path, @path)
          end
        end

        def cleanup
          synchronise do |record|
            unless record.empty? || record["submitted"] == false || record["failure"] || record["ready"]
              raise UserError, "GCE image publication is unresolved. Retry kitchen publish before destroying the source."
            end

            yield
          end
        end
      end
    end
  end
end
