require "kitchen/driver/vcenter"

describe Kitchen::Driver::Vcenter do
  let(:logger) { instance_double(Logger, info: nil, warn: nil, debug: nil, error: nil, fatal: nil, level: 0) }
  let(:platform) { instance_double(Kitchen::Platform, name: "ubuntu-22") }
  let(:suite) { instance_double(Kitchen::Suite, name: "default") }
  let(:instance) { instance_double(Kitchen::Instance, name: "default-ubuntu-22", suite: suite, platform: platform, logger: logger, to_str: "default-ubuntu-22") }

  let(:config) do
    {
      vcenter_username: "user",
      vcenter_password: "pass",
      vcenter_host: "vcenter.local",
      vcenter_disable_ssl_verify: false,
      datacenter: "DC1",
      template: "tpl",
      graceful_shutdown: false,
      graceful_shutdown_timeout: 300,
      vm_wait_interval: 2.0,
      vm_name: "test-vm",
      resource_pool: nil,
      cluster: nil,
      clone_type: :full,
      active_discovery: false,
      aggressive_mode: nil,
      aggressive_os: nil,
      aggressive_username: nil,
      aggressive_password: nil,
      customize: nil,
      network_name: nil,
      networks: [],
      vm_os: nil,
      vm_username: "vagrant",
      vm_password: "vagrant",
    }
  end

  let(:api_client) { instance_double(VSphereAutomation::ApiClient) }
  let(:vm_api) { instance_double(VSphereAutomation::VCenter::VMApi, api_client: api_client) }
  let(:power_api) { instance_double(VSphereAutomation::VCenter::VmPowerApi) }
  let(:guest_power_api) { instance_double(VSphereAutomation::VCenter::VmGuestPowerApi) }

  let(:vm_summary) { double("VmSummary", vm: "vm-123", power_state: "POWERED_ON") }

  subject(:driver) do
    d = described_class.new(config)
    allow(d).to receive(:instance).and_return(instance)
    d.instance_variable_set(:@api_client, api_client)
    d
  end

  before do
    allow(Kitchen).to receive(:logger).and_return(logger)

    # Stub connect to avoid real vCenter connections
    allow(driver).to receive(:connect)
    allow(driver).to receive(:get_vm).with("test-vm").and_return(vm_summary)

    allow(VSphereAutomation::VCenter::VMApi).to receive(:new).and_return(vm_api)
    allow(VSphereAutomation::VCenter::VmPowerApi).to receive(:new).and_return(power_api)
    allow(VSphereAutomation::VCenter::VmGuestPowerApi).to receive(:new).and_return(guest_power_api)

    allow(driver).to receive(:raise_if_unauthenticated)
    allow(vm_api).to receive(:delete)
  end

  describe "#destroy" do
    let(:state) { { vm_name: "test-vm" } }

    context "when vm_name is nil" do
      it "returns early without connecting" do
        expect(driver).not_to receive(:connect)
        driver.destroy({ vm_name: nil })
      end
    end

    context "when VM is not found" do
      before { allow(driver).to receive(:get_vm).with("test-vm").and_return(nil) }

      it "does not attempt shutdown or delete" do
        expect(power_api).not_to receive(:stop)
        expect(vm_api).not_to receive(:delete)
        driver.destroy(state)
      end
    end

    context "when VM is already powered off" do
      let(:vm_summary) { double("VmSummary", vm: "vm-123", power_state: "POWERED_OFF") }

      it "skips shutdown and deletes the VM" do
        expect(power_api).not_to receive(:stop)
        expect(guest_power_api).not_to receive(:shutdown)
        expect(vm_api).to receive(:delete).with("vm-123")
        driver.destroy(state)
      end
    end

    context "with graceful_shutdown disabled (default)" do
      it "hard stops the VM and deletes it" do
        expect(power_api).to receive(:stop).with("vm-123")
        expect(vm_api).to receive(:delete).with("vm-123")
        driver.destroy(state)
      end
    end

    context "with graceful_shutdown enabled" do
      before { config[:graceful_shutdown] = true }

      context "when guest shutdown succeeds within timeout" do
        let(:power_state_off) { double("PowerResult", value: double("PowerInfo", state: "POWERED_OFF")) }

        before do
          allow(guest_power_api).to receive(:shutdown)
          allow(power_api).to receive(:get).with("vm-123").and_return(power_state_off)
        end

        it "sends guest shutdown and does not hard stop" do
          expect(guest_power_api).to receive(:shutdown).with("vm-123")
          expect(power_api).not_to receive(:stop)
          expect(vm_api).to receive(:delete).with("vm-123")
          driver.destroy(state)
        end
      end

      context "when guest shutdown request raises an error" do
        before do
          allow(guest_power_api).to receive(:shutdown).and_raise(RuntimeError, "VMware Tools not running")
        end

        it "falls back to hard stop" do
          expect(power_api).to receive(:stop).with("vm-123")
          expect(vm_api).to receive(:delete).with("vm-123")
          driver.destroy(state)
        end
      end

      context "when guest shutdown times out" do
        let(:power_state_on) { double("PowerResult", value: double("PowerInfo", state: "POWERED_ON")) }

        before do
          config[:graceful_shutdown_timeout] = 1
          config[:vm_wait_interval] = 0.1
          allow(guest_power_api).to receive(:shutdown)
          allow(power_api).to receive(:get).with("vm-123").and_return(power_state_on)
        end

        it "falls back to hard stop after timeout" do
          expect(power_api).to receive(:stop).with("vm-123")
          expect(vm_api).to receive(:delete).with("vm-123")
          driver.destroy(state)
        end
      end

      context "when VM powers off after a few polls" do
        let(:power_state_on) { double("PowerResult", value: double("PowerInfo", state: "POWERED_ON")) }
        let(:power_state_off) { double("PowerResult", value: double("PowerInfo", state: "POWERED_OFF")) }

        before do
          config[:graceful_shutdown_timeout] = 30
          config[:vm_wait_interval] = 0.1
          allow(guest_power_api).to receive(:shutdown)
          call_count = 0
          allow(power_api).to receive(:get).with("vm-123") do
            call_count += 1
            call_count >= 3 ? power_state_off : power_state_on
          end
        end

        it "detects power off and does not hard stop" do
          expect(power_api).not_to receive(:stop)
          expect(vm_api).to receive(:delete).with("vm-123")
          driver.destroy(state)
        end
      end
    end
  end

  describe "#shutdown_vm" do
    it "delegates to hard_stop_vm when graceful_shutdown is false" do
      expect(power_api).to receive(:stop).with("vm-123")
      driver.send(:shutdown_vm, "vm-123")
    end

    it "delegates to graceful_shutdown_vm when graceful_shutdown is true" do
      config[:graceful_shutdown] = true
      config[:graceful_shutdown_timeout] = 1
      config[:vm_wait_interval] = 0.1
      power_state_off = double("PowerResult", value: double("PowerInfo", state: "POWERED_OFF"))
      allow(guest_power_api).to receive(:shutdown)
      allow(power_api).to receive(:get).with("vm-123").and_return(power_state_off)

      expect(guest_power_api).to receive(:shutdown).with("vm-123")
      driver.send(:shutdown_vm, "vm-123")
    end
  end
end
