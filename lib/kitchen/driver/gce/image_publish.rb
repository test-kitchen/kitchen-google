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

require_relative "image_journal"
require_relative "image_source"

module Kitchen
  module Driver
    class Gce < Kitchen::Driver::Base
      # Insert a private custom image from a stopped disk. The only write to
      # Compute is images.insert, even when the original response was lost.
      class ImagePublish
        def self.plan_source(driver, state, config, platform)
          if config[:disks].size != 1 || driver.winrm_transport? || platform.os_type != "unix"
            raise UserError, "Image publication requires a Linux source with one persistent boot disk"
          end

          ImageSource.new(driver, state, destination(config[:image_publish]))
        end

        def self.destination(settings)
          unless settings.is_a?(Hash) && settings[:project].is_a?(String) &&
              settings[:project].match?(/\A[a-z][-a-z0-9]{4,28}[a-z0-9]\z/) &&
              settings[:name].is_a?(String) && settings[:name].match?(/\A#{RESOURCE_NAME_REGEX}\z/)
            raise UserError, "Set image_publish.project and image_publish.name to explicit project and image names"
          end

          { image_project: settings[:project], image_name: settings[:name] }
        end

        def initialize(driver, config, state)
          @driver = driver
          @config = config
          @state = state
          @source = ImageSource.new(driver, state)
          @identity = @source.identity
          @request = @identity[:request_id]
          @journal = ImageJournal.new(config.fetch(:kitchen_root), @request)
        end

        def call
          validate!
          @journal.synchronise do |record|
            @record = record
            raise UserError, record["failure"] if record["failure"]

            Timeout.timeout(@driver.wait_time) do
              @source.verify!
              @client = @driver.connection
              submit unless record["operation"] || record["image_id"]
              wait_for_operation if record["operation"] && !record["completed"]
              wait_for_image
            end
          end
          @driver.info("Published projects/#{@project}/global/images/#{@name} (ID #{@record["image_id"]})")
          @destination
        rescue Google::Apis::Error, Timeout::Error => e
          raise UserError, "Publishing #{@project}/#{@name}: #{e.class} #{e.message}. " \
            "Source retained. Retry kitchen publish with the same configuration."
        end

        def cleanup
          @journal.synchronise do |record|
            @record = record
            reconcile_cleanup! if @journal.outstanding?
            yield if @source.safe_to_delete?
          end
        end

        private

        # A refused destroy invalidates verification in Core. Inspect only the
        # original destination via GET. New identity evidence stays local.
        def reconcile_cleanup!
          @project = @identity.fetch(:destination).fetch(:image_project)
          @name = @identity.fetch(:destination).fetch(:image_name)
          @client = @driver.connection
          return if terminal_result?

          raise UserError, "GCE image publication is unresolved for #{@project}/#{@name}. " \
            "Retry kitchen destroy when the original request has finished. Never remove the checkpoints."
        rescue Google::Apis::Error, Timeout::Error => e
          raise UserError, "GCE image publication is unresolved for #{@project}/#{@name}: #{e.message}. Retry kitchen destroy."
        end

        def terminal_result?
          if @record["operation"] && !@record["completed"]
            operation = lookup_operation(@record["operation"])
            if operation
              checkpoint_operation!(operation)
              return false unless operation.status == "DONE"
              return confirmed_request?(operation) if operation_failed?(operation)
            end
          end

          image = find_image
          return false unless image && matching_image?(image)

          remember_image_id(image)
          %w{READY FAILED}.include?(image.status)
        end

        def lookup_operation(name)
          @client.get_global_operation(@project, name)
        rescue Google::Apis::ClientError => e
          # Completed operations expire. Only a matching terminal image suffices.
          raise unless e.status_code == 404

          nil
        end

        def validate!
          unless @state[:last_action] == "verify" && @state[:last_error].nil? &&
              !@state[:verification_in_progress] && !@state[:publication_cleanup_pending]
            raise UserError, "Run kitchen verify successfully before publishing"
          end

          settings = @config[:image_publish]
          @destination = self.class.destination(settings)
          raise UserError, "The image destination changed since create" unless @destination == @identity[:destination]
          unless settings[:prepared_linux] == true && !@driver.winrm_transport?
            raise UserError, "Prepare and shut down the Linux guest, then set image_publish.prepared_linux to true"
          end
          unless @driver.wait_time.is_a?(Numeric) && @driver.wait_time > 0 &&
              @driver.refresh_rate.is_a?(Numeric) && @driver.refresh_rate >= 0
            raise UserError, "Set a positive wait_time and a non-negative refresh_rate"
          end

          @project = @destination[:image_project]
          @name = @destination[:image_name]
        end

        def submit
          existing = find_image
          if existing
            raise UserError, "Image collision at #{@project}/#{@name}" unless @record["submitted"]

            verify_image!(existing)
            return
          end

          payload = Google::Apis::ComputeV1::Image.new(name: @name, source_disk: @source.disk_url,
            labels: { "kitchen-request" => @request })
          retrying = @record["submitted"]
          @journal.save("submitted" => true)
          operation = insert(payload, retrying)
          return unless operation

          raise UserError, "Missing global operation name. Retry kitchen publish." if operation.name.to_s.empty?

          check_operation(operation)
        end

        def insert(payload, retrying)
          @client.insert_image(@project, payload, request_id: @request, force_create: false)
        rescue Google::Apis::ClientError => e
          if e.status_code == 409
            current = find_image
            raise UserError, "Image collision at #{@project}/#{@name}. Retry kitchen publish to confirm ownership." unless current

            verify_image!(current)
            return
          end
          # A rejection on retry cannot disprove an earlier accepted request.
          @journal.save("submitted" => false) if !retrying && [400, 403, 404].include?(e.status_code)
          raise
        end

        def find_image
          @client.get_image(@project, @name)
        rescue Google::Apis::ClientError => e
          raise unless e.status_code == 404

          nil
        end

        def wait_for_operation
          loop do
            operation = lookup_operation(@record["operation"])
            return unless operation

            check_operation(operation)
            return if @record["completed"]

            sleep @driver.refresh_rate
          end
        end

        # A RUNNING operation can be the only response with a target ID.
        # Save the first ID with the operation name before another network call.
        def checkpoint_operation!(operation)
          if (@record["operation"] && @record["operation"] != operation.name) ||
              (operation.client_operation_id && operation.client_operation_id != @request)
            raise UserError, "Unexpected global operation for #{@project}/#{@name}"
          end

          target = operation.target_id.to_s if operation.target_id.to_i > 0
          if target && @record["image_id"] && @record["image_id"] != target
            raise UserError, "Conflicting target ID for #{@project}/#{@name}. Source retained."
          end
          return if @record["operation"] && (!target || @record["image_id"])

          @journal.save("operation" => operation.name, "image_id" => @record["image_id"] || target)
        end

        def confirmed_request?(operation)
          operation.client_operation_id == @request
        end

        def operation_failed?(operation)
          operation.error || operation.http_error_status_code.to_i >= 400
        end

        def check_operation(operation)
          checkpoint_operation!(operation)
          return unless operation.status == "DONE"

          if operation_failed?(operation)
            details = Array(operation.error&.errors).map { |error| "#{error.code} #{error.message}" }
            details << operation.http_error_message
            message = "Global operation #{operation.name} failed: #{details.compact.join(", ")}"
            unless confirmed_request?(operation)
              raise UserError, "#{message}. Missing request ID. Source retained. Retry kitchen publish."
            end

            fail_publication(message, terminal: true)
          end

          @journal.save("completed" => true)
        end

        def wait_for_image
          loop do
            current = find_image
            if current
              verify_image!(current)
              if current.status == "READY"
                @journal.save("ready" => true)
                return
              end
              unless current.status == "PENDING"
                fail_publication("Image #{@project}/#{@name} is #{current.status}", terminal: current.status == "FAILED")
              end
            elsif @record["ready"]
              raise UserError, "Previously published image #{@project}/#{@name} is missing"
            end
            sleep @driver.refresh_rate
          end
        end

        def matching_image?(image)
          image_id = @record["image_id"]
          image.name == @name && image.labels.to_h["kitchen-request"] == @request &&
            image.id.to_i > 0 && (!image_id || image_id == image.id.to_s) &&
            image.source_disk == @source.disk_url && image.source_disk_id.to_s == @identity[:disk_id]
        end

        def verify_image!(image)
          unless matching_image?(image)
            fail_publication("Image collision at #{@project}/#{@name}: image or source identity differs")
          end
          remember_image_id(image)
        end

        def remember_image_id(image)
          @journal.save("image_id" => image.id.to_s) unless @record["image_id"]
        end

        def fail_publication(message, terminal: false)
          @journal.save("failure" => message, "terminal_failure" => terminal && @request)
          raise UserError, message
        end
      end
    end
  end
end
