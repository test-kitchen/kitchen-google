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

module Kitchen
  module Driver
    class Gce < Kitchen::Driver::Base
      # Identity of an opt-in builder. Never infer ownership from a reusable VM
      # or disk name, including during cleanup after a failed create.
      class ImageSource
        def initialize(driver, state, destination = nil)
          @destination = destination
          @driver = driver
          @state = state
          @record = state[:gce_image_source]
        end

        def start!(payload)
          @record = @state[:gce_image_source] = {
            project: @driver.project, zone: @state[:zone], name: payload.name,
            disk: payload.disks.first.initialize_params.disk_name, destination: @destination,
            request_id: SecureRandom.uuid
          }
        end

        def capture!(server, operation)
          @record[:instance_id] = operation.target_id.to_s
          check_instance!(server)
          disk = boot_disk
          raise UserError, "Missing boot disk identity" unless disk.id.to_i > 0 && disk.name == @record[:disk]

          @record[:disk_id] = disk.id.to_s
        end

        def identity
          unless @record.is_a?(Hash) && Array(@state[:created_disks]).empty? &&
              @record[:project] == @driver.project && @record[:zone] == @state[:zone] &&
              @record[:name] == @state[:server_name] && @record[:request_id].to_s.match?(/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/)
            raise UserError, "Create a new Kitchen source with image_publish configured. Source identity is missing or changed."
          end

          @record
        end

        def verify!
          server = fetch_instance
          check_instance!(server)
          raise UserError, "Stop the prepared source before publishing (expected TERMINATED)" unless server.status == "TERMINATED"

          disk = boot_disk
          check_disk!(disk)
          raise UserError, "The boot disk must be READY" unless disk.status == "READY"

          if Array(disk.licenses).any? { |url| url.match?(/windows/i) } ||
              Array(disk.guest_os_features).any? { |feature| feature.type == "WINDOWS" }
            raise UserError, "Only prepared Linux sources can be published"
          end
        end

        def safe_to_delete?
          server = fetch_instance(allow_missing: true)
          return false unless server

          check_instance!(server)
          check_disk!(boot_disk)
          true
        end

        def disk_url
          "#{zone_url}/disks/#{@record[:disk]}"
        end

        private

        def zone_url
          "https://www.googleapis.com/compute/v1/projects/#{@record[:project]}/zones/#{@record[:zone]}"
        end

        def fetch_instance(allow_missing: false)
          @driver.connection.get_instance(identity[:project], @record[:zone], @record[:name])
        rescue Google::Apis::ClientError => e
          raise unless allow_missing && e.status_code == 404

          nil
        end

        def boot_disk
          @driver.connection.get_disk(@record[:project], @record[:zone], @record[:disk])
        end

        def check_instance!(server)
          unless server.id.to_i > 0 && server.id.to_s == @record[:instance_id] && server.name == @record[:name]
            raise UserError, "Cannot confirm the original Kitchen instance ID. Check the source manually."
          end

          boot = server.disks&.first
          unless server.disks&.size == 1 && boot.boot && boot.type == "PERSISTENT" && boot.source == disk_url
            raise UserError, "Expected only the original persistent boot disk #{disk_url}"
          end
        end

        def check_disk!(disk)
          unless disk.id.to_i > 0 && disk.id.to_s == @record[:disk_id] && disk.name == @record[:disk]
            raise UserError, "Cannot confirm the original boot disk ID. Check the source manually."
          end
          unless disk.users == ["#{zone_url}/instances/#{@record[:name]}"]
            raise UserError, "The boot disk must be attached only to the Kitchen source"
          end
        end
      end
    end
  end
end
