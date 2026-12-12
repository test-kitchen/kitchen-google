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

require "tmpdir"

RSpec.describe Kitchen::Driver::Gce, "#publish" do
  include_context "a GCE driver"

  around do |example|
    Dir.mktmpdir { |dir| @root = dir; example.run }
  end

  let(:settings) { { project: "image-project", name: "tested-1", prepared_linux: true } }
  let(:driver_config) { { image_publish: settings, inst_name: "builder", kitchen_root: @root } }
  let(:state) { {} }
  let(:zone_url) { "https://www.googleapis.com/compute/v1/projects/test-project/zones/test-zone-1a" }
  let(:disk_url) { "#{zone_url}/disks/builder-disk1" }
  let(:boot) { ComputeApi::M::AttachedDisk.new(source: disk_url, boot: true, type: "PERSISTENT") }
  let(:server) { ComputeApi.instance(name: "builder").tap { |vm| vm.id = 123; vm.disks = [boot] } }
  let(:disk) do
    ComputeApi::M::Disk.new(id: 456, name: "builder-disk1", status: "READY",
      users: ["#{zone_url}/instances/builder"], licenses: ["projects/ubuntu-os-cloud/global/licenses/ubuntu-2204-lts"])
  end
  let(:operation) { ComputeApi.operation(name: "global-op", status: "RUNNING") }
  let(:done) { ComputeApi.operation(name: "global-op").tap { |op| op.target_id = 789 } }
  let(:coordinates) { { image_project: "image-project", image_name: "tested-1" } }
  let(:image) do
    ComputeApi::M::Image.from_json(JSON.generate(
      id: "789", name: "tested-1", status: "READY", sourceDisk: disk_url,
      sourceDiskId: "456", labels: { "kitchen-request" => @request }
    ))
  end

  def create_source
    allow_successful_create(server: server)
    allow(compute).to receive(:get_zone_operation).and_return(ComputeApi.operation.tap { |op| op.target_id = 123 })
    allow(compute).to receive(:get_disk).with("test-project", "test-zone-1a", "builder-disk1").and_return(disk)
    driver.create(state)
    server.status = "TERMINATED"
    state[:last_action] = "verify"
  end

  def missing
    Google::Apis::ClientError.new("not found", status_code: 404)
  end

  def stub_publication
    allow(compute).to receive(:get_image).with("image-project", "tested-1") do
      raise missing unless @request

      image
    end
    allow(compute).to receive(:insert_image) do |project, payload, **options|
      @request = options.fetch(:request_id)
      expect(@request).to match(/\A[0-9a-f-]{36}\z/)
      expect(options[:force_create]).to be(false)
      expect(project).to eq("image-project")
      expect(payload.name).to eq("tested-1")
      expect(payload.source_disk).to eq(disk_url)
      expect(payload.labels).to eq("kitchen-request" => @request)
      expect(payload.family).to be_nil
      operation
    end
    allow(compute).to receive(:get_global_operation).with("image-project", "global-op").and_return(done)
  end

  it "publishes a stopped boot disk, retaining the source, and boots from the returned coordinates" do
    create_source
    stub_publication
    expect(compute).not_to receive(:delete_instance)
    expect(compute).not_to receive(:delete_disk)
    expect(compute).to receive(:get_global_operation).with("image-project", "global-op").and_return(operation, done)
    result = driver.publish(state)
    expect(result).to eq(coordinates)
    expect(log).to include("projects/image-project/global/images/tested-1")

    consumer = described_class.new(base_config.merge(result))
    consumer.finalize_config!(kitchen_instance)
    allow(consumer).to receive(:connection).and_return(compute)
    expect(compute).to receive(:insert_instance) do |_, _, vm|
      expect(vm.disks.first.initialize_params.source_image).to eq("projects/image-project/global/images/tested-1")
      ComputeApi.operation
    end
    consumer.create({})
  end

  context "over loopback HTTP", :loopback do
    let(:id) { state[:gce_image_source][:request_id] }
    let(:responses) do
      [
        ["200 OK", { name: "builder", id: "123", status: "TERMINATED",
                     disks: [{ type: "PERSISTENT", boot: true, source: disk_url }] }],
        ["200 OK", { name: disk.name, id: "456", status: "READY", users: disk.users, licenses: disk.licenses }],
        ["404 Not Found", { error: { code: 404, message: "not found" } }],
        ["200 OK", { name: "op", status: "PENDING", clientOperationId: id }],
        ["200 OK", { name: "op", status: "RUNNING", clientOperationId: id }],
        ["200 OK", { name: "op", status: "DONE", targetId: "789", clientOperationId: id }],
        ["200 OK", { name: "tested-1", id: "789", sourceDisk: disk_url, sourceDiskId: "456",
                     status: "READY", labels: { "kitchen-request" => id } }],
      ]
    end
    let(:peer) { LoopbackCompute.new(responses) }

    before { create_source }

    def publish_over_http
      peer.run do |client|
        allow(driver).to receive(:connection).and_return(client)
        driver.publish(state)
      end
    end

    it "serialises the exact insert, polls global operations and decodes the image" do
      expect(publish_over_http).to eq(coordinates)
      path = "/compute/v1/projects/image-project/global"
      expect(peer.requests.map { |method, uri, _| "#{method} #{uri.path}" }).to eq([
        "GET /compute/v1/projects/test-project/zones/test-zone-1a/instances/builder",
        "GET /compute/v1/projects/test-project/zones/test-zone-1a/disks/builder-disk1",
        "GET #{path}/images/tested-1", "POST #{path}/images",
        "GET #{path}/operations/op", "GET #{path}/operations/op", "GET #{path}/images/tested-1"
      ])
      _, uri, body = peer.requests.fetch(3)
      expect(URI.decode_www_form(uri.query).to_h).to include("requestId" => id, "forceCreate" => "false")
      expect(JSON.parse(body)).to eq("name" => "tested-1", "sourceDisk" => disk_url,
        "labels" => { "kitchen-request" => id })
      expect(peer.requests.map(&:last)).to all(satisfy { |headers| !headers.key?("authorization") })
    end

    it "fails on an embedded operation error even with HTTP 200" do
      responses[5].last[:error] = { errors: [{ code: "QUOTA_EXCEEDED", message: "quota exhausted" }] }
      expect { publish_over_http }.to raise_error(Kitchen::UserError, /QUOTA_EXCEEDED quota exhausted/)
      expect(peer.requests.size).to eq(6)
    end
  end

  it "does not adopt a legacy state by VM name" do
    expect { driver.publish(server_name: "builder", last_action: "verify") }
      .to raise_error(Kitchen::UserError, /identity/)
  end

  it "does not delete another instance when builder creation collides" do
    allow_successful_create
    allow(compute).to receive(:insert_instance).and_raise(Google::Apis::ClientError.new("exists", status_code: 409))
    expect(compute).not_to receive(:delete_instance)
    expect { driver.create(state) }.to raise_error(Google::Apis::ClientError)
    expect { driver.destroy(state) }.to raise_error(Kitchen::UserError, /instance ID/)
  end

  it "pins the instance ID from the completed insert, never a replacement observed by name" do
    server.id = 999
    expect { create_source }.to raise_error(Kitchen::UserError, /instance ID/)
    expect(compute).not_to have_received(:delete_instance)
  end

  [nil, "bad/name", "MyImage", "a" * 64, "invalid-"].each do |name|
    it "refuses an invalid destination name #{name.inspect} before insertion" do
      settings[:name] = name
      allow_valid_configuration
      expect { driver.create(state) }.to raise_error(Kitchen::UserError, /image_publish.name/)
    end
  end

  it "requires an explicit destination project" do
    settings.delete(:project)
    allow_valid_configuration
    expect { driver.create(state) }.to raise_error(Kitchen::UserError, /image_publish.project/)
  end

  it "refuses a multi-disk builder before inserting anything" do
    driver_config[:disks] = { system: { boot: true }, data: {} }
    allow_valid_configuration
    expect { driver.create(state) }.to raise_error(Kitchen::UserError, /one persistent/)
  end

  context "with a recorded source" do
    before do
      create_source
      stub_publication
    end

    [{ last_action: "create" }, { last_error: "failed" }, { verification_in_progress: true },
      { publication_cleanup_pending: true }].each do |change|
        it "refuses publication with #{change.inspect}" do
          expect { driver.publish(state.merge(change)) }.to raise_error(Kitchen::UserError, /verify/)
          expect(compute).not_to have_received(:insert_image)
        end
      end

    it "requires explicit Linux preparation for the publication" do
      driver_config_hash[:image_publish][:prepared_linux] = "true"
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /prepared_linux/)
    end

    it "rejects a different destination on a later run" do
      driver_config_hash[:image_publish][:name] = "different"
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /destination changed/)
    end

    it "refuses a changed source project for publication and cleanup" do
      driver_config_hash[:project] = "other-project"
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /identity/)
      expect { driver.destroy(state) }.to raise_error(Kitchen::UserError, /identity/)
      expect(compute).not_to have_received(:delete_instance)
    end

    %w{RUNNING STOPPING SUSPENDED}.each do |status|
      it "never captures or stops a #{status} VM" do
        server.status = status
        expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /TERMINATED/)
        expect(compute).not_to have_received(:insert_image)
      end
    end

    it "rejects a Windows disk even if the transport is SSH" do
      disk.licenses = ["projects/windows-cloud/global/licenses/windows-server"]
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /Linux/)
    end

    it "rejects another user of the disk" do
      disk.users << "#{zone_url}/instances/other"
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /attached only/)
    end

    {
      "a replacement VM" => -> { server.id = 124 },
      "a replacement disk" => -> { disk.id = 457 },
      "a different disk link" => -> { boot.source = "#{zone_url}/disks/replacement" },
      "an extra disk" => -> { server.disks << boot.dup },
      "a scratch disk" => -> { boot.type = "SCRATCH" },
      "a non-boot disk" => -> { boot.boot = false },
    }.each do |description, change|
      it "refuses to capture or delete #{description}" do
        instance_exec(&change)
        expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /original/)
        expect { driver.destroy(state) }.to raise_error(Kitchen::UserError, /original/)
        expect(compute).not_to have_received(:insert_image)
        expect(compute).not_to have_received(:delete_instance)
      end
    end

    it "does not treat a forbidden image lookup as absence" do
      allow(compute).to receive(:get_image).and_raise(Google::Apis::ClientError.new("denied", status_code: 403))
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /denied/)
      expect(compute).not_to have_received(:insert_image)
    end

    it "reports a rejected insert without modifying IAM or the VM" do
      allow(compute).to receive(:insert_image).and_raise(Google::Apis::ClientError.new("denied", status_code: 403))
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /denied/)
      expect(compute).not_to have_received(:delete_instance)
    end

    it "does not overwrite an existing image" do
      allow(compute).to receive(:get_image).and_return(ComputeApi.image)
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /collision/)
      expect(compute).not_to have_received(:insert_image)
    end

    it "detects a competing insert between lookup and creation" do
      allow(compute).to receive(:insert_image) do
        @request = "other"
        raise Google::Apis::ClientError.new("already exists", status_code: 409)
      end
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /collision/)
    end

    it "waits for visibility and READY after DONE" do
      statuses = [nil, nil, "PENDING", "READY"]
      allow(compute).to receive(:get_image) do
        status = statuses.shift
        raise missing unless status

        image.tap { |i| i.status = status }
      end
      expect(driver.publish(state)).to eq(coordinates)
      expect(statuses).to be_empty
    end

    it "reports a FAILED image without claiming success" do
      allow(compute).to receive(:get_image) do
        raise missing unless @request

        image.tap { |i| i.status = "FAILED" }
      end
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /FAILED/)
      expect(log).not_to include("Published")
    end

    it "does not reinsert after an immediate operation failure" do
      failed = ComputeApi.operation(errors: [{ code: "BAD_REQUEST", message: "bad image" }])
      failed.client_operation_id = state.fetch(:gce_image_source).fetch(:request_id)
      allow(compute).to receive(:insert_image).and_return(failed)
      2.times { expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /BAD_REQUEST bad image/) }
      expect(compute).to have_received(:insert_image).once
    end

    it "reuses the UUID and identical payload after losing an insert response" do
      requests = []
      allow(compute).to receive(:insert_image) do |project, payload, **options|
        requests << [project, payload.to_json, options]
        raise Google::Apis::TransmissionError, "lost response" if requests.size == 1

        @request = options[:request_id]
        operation
      end
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /lost response/)
      expect { driver.destroy(state) }.to raise_error(Kitchen::UserError, /unresolved/)
      expect(compute).not_to have_received(:delete_instance)
      expect(driver.publish(state)).to eq(coordinates)
      expect(requests.size).to eq(2)
      expect(requests.uniq.size).to eq(1)
    end

    it "reconciles a matching image after a lost response" do
      allow(compute).to receive(:insert_image) do |_, _, **options|
        @request = options[:request_id]
        raise Timeout::Error
      end
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /Retry/)
      expect(driver.publish(state)).to eq(coordinates)
      expect(compute).to have_received(:insert_image).once
    end

    it "recovers only by reading a matching image after a lost response and failed destroy" do
      allow(compute).to receive(:insert_image).and_raise(Timeout::Error)
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /Retry/)
      expect { driver.destroy(state) }.to raise_error(Kitchen::UserError, /unresolved/)
      state[:last_error] = "Kitchen::UserError"
      @request = state[:gce_image_source][:request_id]
      image.source_disk_id = "999"
      expect { driver.destroy(state) }.to raise_error(Kitchen::UserError, /unresolved/)
      expect(compute).not_to have_received(:delete_instance)
      image.source_disk_id = "456"
      driver.destroy(state)
      expect(compute).to have_received(:insert_image).once
      expect(compute).not_to have_received(:get_global_operation)
      expect(compute).to have_received(:delete_instance).once
    end

    it "resumes a known operation before accepting a visible image" do
      allow(compute).to receive(:get_global_operation).and_raise(Timeout::Error)
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /Retry/)
      failed = ComputeApi.operation(name: "global-op", errors: [{ code: "DENIED", message: "permission missing" }])
      allow(compute).to receive(:get_global_operation).and_return(failed)
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /DENIED permission missing/)
      expect(compute).to have_received(:insert_image).once
    end

    it "verifies the image after global operation expiry" do
      allow(compute).to receive(:get_global_operation).and_raise(missing)
      expect(driver.publish(state)).to eq(coordinates)
    end

    it "checks both the target ID and the original disk ID on every retry" do
      expect(driver.publish(state)).to eq(coordinates)
      image.source_disk_id = "999"
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /collision/)
      expect(compute).to have_received(:insert_image).once
    end

    it "rejects a replacement image with copied labels" do
      expect(driver.publish(state)).to eq(coordinates)
      image.id = 777
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /collision/)
    end

    it "never recreates a deleted result on retry" do
      driver.publish(state)
      allow(compute).to receive(:get_image).and_raise(missing)
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /missing/)
      expect(compute).to have_received(:insert_image).once
    end

    it "keeps the source if a global operation cannot be read" do
      allow(compute).to receive(:get_global_operation).and_raise(Google::Apis::ClientError.new("denied", status_code: 403))
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /denied/)
      expect { driver.destroy(state) }.to raise_error(Kitchen::UserError, /unresolved/)
      expect(compute).not_to have_received(:delete_instance)
      allow(compute).to receive(:get_global_operation).and_return(done)
      expect(driver.publish(state)).to eq(coordinates)
      expect(compute).to have_received(:insert_image).once
    end

    context "when publication was interrupted" do
      before do
        operation.target_id = 789
        allow(compute).to receive(:get_global_operation).and_raise(Timeout::Error)
        expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /Retry/)
        allow(compute).to receive(:get_global_operation).and_raise(missing)
      end

      it "rejects a replacement after the operation expires" do
        image.id = 777
        expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /collision/)
        2.times { expect { driver.destroy(state) }.to raise_error(Kitchen::UserError, /unresolved/) }
        expect(compute).not_to have_received(:delete_instance)
      end

      it "refuses a conflicting DONE and keeps the first target ID" do
        done.target_id = 777
        allow(compute).to receive(:get_global_operation).and_return(done)
        image.id = 777
        expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /target ID/)
        expect { driver.destroy(state) }.to raise_error(Kitchen::UserError, /target ID/)
        allow(compute).to receive(:get_global_operation).and_raise(missing)
        expect { driver.destroy(state) }.to raise_error(Kitchen::UserError, /unresolved/)
        expect(compute).not_to have_received(:delete_instance)
      end

      it "keeps the target ID if DONE omits it" do
        done.target_id = nil
        allow(compute).to receive(:get_global_operation).and_return(done)
        image.id = 777
        expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /collision/)
      end

      it "accepts the original READY image on cleanup after expiry without re-inserting" do
        state[:last_error] = "Kitchen::UserError"
        driver_config_hash[:image_publish] = nil
        driver.destroy(state)
        expect(compute).to have_received(:insert_image).once
        expect(compute).to have_received(:delete_instance).once
      end

      it "keeps an uncorrelated DONE failure pending when publish retries before destroy" do
        failed = ComputeApi.operation(name: "global-op", errors: [{ code: "DENIED", message: "permission missing" }])
        allow(compute).to receive(:get_global_operation).and_return(failed)
        expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /DENIED permission missing/)
        expect { driver.destroy(state) }.to raise_error(Kitchen::UserError, /unresolved/)
        expect(compute).not_to have_received(:delete_instance)
        expect(state).to have_key(:gce_image_source)

        done.client_operation_id = @request
        allow(compute).to receive(:get_global_operation).and_return(done)
        driver.destroy(state)
        expect(compute).to have_received(:insert_image).once
        expect(compute).to have_received(:delete_instance).once
      end

      it "rechecks a legacy boolean failure checkpoint before cleanup" do
        journal = Kitchen::Driver::Gce::ImageJournal.new(@root, @request)
        journal.synchronise { journal.save("failure" => "uncertain", "terminal_failure" => true) }
        allow(compute).to receive(:get_global_operation).and_return(operation)
        expect { driver.destroy(state) }.to raise_error(Kitchen::UserError, /unresolved/)
        expect(compute).not_to have_received(:delete_instance)
      end

      it "requires a matching request ID to release the source on operation failure alone" do
        failed = ComputeApi.operation(name: "global-op", errors: [{ code: "DENIED", message: "permission missing" }])
        allow(compute).to receive(:get_global_operation).and_return(failed)
        expect { driver.destroy(state) }.to raise_error(Kitchen::UserError, /unresolved/)
        failed.client_operation_id = @request
        driver.destroy(state)
        expect(compute).to have_received(:delete_instance).once
        expect(compute).to have_received(:insert_image).once
      end

      it "keeps the source for a missing, pending or unrelated image" do
        allow(compute).to receive(:get_image).and_raise(missing)
        expect { driver.destroy(state) }.to raise_error(Kitchen::UserError, /unresolved/)
        allow(compute).to receive(:get_image).and_return(image)
        image.status = "PENDING"
        expect { driver.destroy(state) }.to raise_error(Kitchen::UserError, /unresolved/)
        image.status = "READY"
        image.labels = { "kitchen-request" => "foreign" }
        expect { driver.destroy(state) }.to raise_error(Kitchen::UserError, /unresolved/)
        expect(compute).not_to have_received(:delete_instance)
        expect(compute).to have_received(:insert_image).once
      end
    end

    it "remembers the first target ID from a RUNNING poll when DONE omits it" do
      running = ComputeApi.operation(name: "global-op", status: "RUNNING")
      running.target_id = 777
      done.target_id = nil
      allow(compute).to receive(:get_global_operation).and_return(running, done)
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /collision/)
    end

    it "remembers a target first observed by cleanup even after the operation expires" do
      allow(compute).to receive(:get_global_operation).and_raise(Timeout::Error)
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /Retry/)
      operation.target_id = 777
      allow(compute).to receive(:get_global_operation).and_return(operation)
      expect { driver.destroy(state) }.to raise_error(Kitchen::UserError, /unresolved/)
      allow(compute).to receive(:get_global_operation).and_raise(missing)
      expect { driver.destroy(state) }.to raise_error(Kitchen::UserError, /unresolved/)
      expect(compute).not_to have_received(:delete_instance)
    end

    it "refuses an operation from a different request" do
      done.client_operation_id = "another-request"
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /Unexpected global operation/)
    end

    it "fails on a different target ID on the first attempt" do
      done.target_id = 999
      expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /collision/)
    end

    it "does not discard state on a forbidden cleanup lookup" do
      allow(compute).to receive(:get_instance).and_raise(Google::Apis::ClientError.new("denied", status_code: 403))
      expect { driver.destroy(state) }.to raise_error(Google::Apis::ClientError, /denied/)
      expect(state).to have_key(:gce_image_source)
      expect(compute).not_to have_received(:delete_instance)
    end

    it "serialises cleanup and publication across driver instances" do
      journal = Kitchen::Driver::Gce::ImageJournal.new(@root, state[:gce_image_source][:request_id])
      journal.synchronise do
        expect { driver.publish(state) }.to raise_error(Kitchen::UserError, /in progress/)
        expect { driver.destroy(state) }.to raise_error(Kitchen::UserError, /in progress/)
      end
      expect(compute).not_to have_received(:insert_image)
      expect(compute).not_to have_received(:delete_instance)
    end

    it "allows explicit source cleanup after publication, retaining the image" do
      driver.publish(state)
      expect(compute).to receive(:delete_instance).with("test-project", "test-zone-1a", "builder").and_return(ComputeApi.operation)
      driver.destroy(state)
      expect(state).not_to have_key(:gce_image_source)
    end
  end

  if Kitchen::Instance.method_defined?(:publish)
    require "kitchen/cli"
    require "kitchen/provisioner/dummy"
    require "kitchen/verifier/dummy"

    context "through Kitchen::Instance#publish" do
      let(:file) { Kitchen::StateFile.new(@root, "default-ubuntu-2204") }
      let(:core_driver) { described_class.new(base_config.merge(driver_config)) }
      let(:verifier) { Kitchen::Verifier::Dummy.new({}) }
      let(:core) do
        Kitchen::Instance.new(
          suite: Kitchen::Suite.new(name: "default"),
          platform: Kitchen::Platform.new(name: "ubuntu-22.04"),
          logger: Kitchen::Logger.new(logdev: logged_output),
          driver: core_driver,
          state_file: file,
          lifecycle_hooks: Kitchen::LifecycleHooks.new({}, file),
          provisioner: Kitchen::Provisioner::Dummy.new({}),
          verifier: verifier,
          transport: Kitchen::Transport::Dummy.new({})
        )
      end

      before do
        create_source
        server.status = "RUNNING"
        file.write(state.merge(last_action: "setup"))
        allow(core_driver).to receive(:connection).and_return(compute)
        stub_publication
      end

      it "gates the driver on verification, round-trips state and returns reusable coordinates" do
        expect { core.publish }.to raise_error(Kitchen::ActionFailed, /verify/)
        expect(compute).not_to have_received(:insert_image)
        core.verify
        server.status = "TERMINATED"
        expect(core.publish).to eq(coordinates)
        expect(core.publish).to eq(coordinates)
        expect(compute).to have_received(:insert_image).once
        expect(file.read[:server_name]).to eq("builder")
      end

      it "recovers through the CLI after a refused destroy invalidates verification" do
        previous_logger = Kitchen.logger
        Dir.chdir(@root) do
          File.write("kitchen.yml", <<~YAML)
            driver:
              name: gce
              project: test-project
              zone: test-zone-1a
              image_name: test-image
              image_publish:
                project: image-project
                name: tested-1
                prepared_linux: true
            transport: {name: dummy}
            provisioner: {name: dummy}
            verifier: {name: dummy}
            platforms: [{name: ubuntu-22.04}]
            suites: [{name: default}]
          YAML
          allow(Kitchen::Loader::YAML).to receive(:from_environment) do
            Kitchen::Loader::YAML.new(global_config: "empty.yml")
          end
          allow(described_class).to receive(:new).and_wrap_original do |constructor, *args|
            constructor.call(*args).tap { |d| allow(d).to receive(:connection).and_return(compute) }
          end
          cli = ->(action) { Kitchen::CLI.start([action, "default-ubuntu-2204", "--log-level=error"]) }
          cli.call("verify")
          server.status = "TERMINATED"
          allow(compute).to receive(:get_global_operation).and_raise(Timeout::Error)
          expect { cli.call("publish") }.to raise_error(Kitchen::ActionFailed, /Retry/)
          allow(compute).to receive(:get_global_operation).and_return(operation)
          expect { cli.call("destroy") }.to raise_error(Kitchen::ActionFailed, /unresolved/)
          expect(file.read[:last_error]).to eq("Kitchen::UserError")
          expect(compute).not_to have_received(:delete_instance)

          done.client_operation_id = @request
          allow(compute).to receive(:get_global_operation).and_return(done)
          expect { cli.call("publish") }.to raise_error(Kitchen::ActionFailed, /verify/)
          cli.call("destroy")
          expect(file.read).to be_empty
          expect(compute).to have_received(:insert_image).once
          expect(compute).to have_received(:delete_instance).with("test-project", "test-zone-1a", "builder").once
        end
      ensure
        Kitchen.logger = previous_logger
      end

      it "blocks a failed re-verification" do
        core.verify
        allow(verifier).to receive(:call).and_raise(Kitchen::ActionFailed, "check failed")
        expect { core.verify }.to raise_error(Kitchen::InstanceFailure)
        expect { core.publish }.to raise_error(Kitchen::ActionFailed, /verify/)
        expect(compute).not_to have_received(:insert_image)
      end
    end
  end
end
