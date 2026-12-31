{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.universe.win-vm;

  parsePci = addr: let
    m = builtins.match "([0-9a-fA-F]{4}):([0-9a-fA-F]{2}):([0-9a-fA-F]{2})\\.([0-9a-fA-F])" addr;
  in
    assert lib.assertMsg (m != null) "universe.win-vm: invalid PCI address '${addr}' (expected DDDD:BB:SS.F)"; {
      domain = "0x${builtins.elemAt m 0}";
      bus = "0x${builtins.elemAt m 1}";
      slot = "0x${builtins.elemAt m 2}";
      function = "0x${builtins.elemAt m 3}";
    };

  gpuPci = parsePci cfg.gpuPciAddress;
  gpuAudioPci = parsePci cfg.gpuAudioPciAddress;
  nvmePcis = map parsePci cfg.nvmePciAddresses;
  usbControllerPcis = map parsePci cfg.usbControllerPciAddresses;

  vcpuCount = builtins.length cfg.vcpuPins;
  memoryKib = cfg.memoryMiB * 1024;
  kvmfrBytes = cfg.kvmfrSizeMiB * 1024 * 1024;

  vcpuPinXml = lib.concatStringsSep "\n" (
    lib.imap0 (
      idx: hostCpu: "    <vcpupin vcpu='${toString idx}' cpuset='${toString hostCpu}'/>"
    )
    cfg.vcpuPins
  );

  nvmeHostdevXml = lib.concatStringsSep "\n" (
    lib.imap0 (
      idx: pci: ''
        <hostdev mode='subsystem' type='pci' managed='no'>
          <source>
            <address domain='${pci.domain}' bus='${pci.bus}' slot='${pci.slot}' function='${pci.function}'/>
          </source>
          ${lib.optionalString (idx == 0) "<boot order='1'/>"}
        </hostdev>
      ''
    )
    nvmePcis
  );

  usbControllerHostdevXml = lib.concatStringsSep "\n" (
    map (
      pci: ''
        <hostdev mode='subsystem' type='pci' managed='no'>
          <source>
            <address domain='${pci.domain}' bus='${pci.bus}' slot='${pci.slot}' function='${pci.function}'/>
          </source>
        </hostdev>
      ''
    )
    usbControllerPcis
  );

  interfaceXml =
    if cfg.virtualNic == "none"
    then ""
    else if cfg.virtualNic == "bridge"
    then ''
      <interface type='bridge'>
        <source bridge='${cfg.lanBridge}'/>
        <model type='${cfg.nicModel}'/>
      </interface>
    ''
    else ''
      <interface type='network'>
        <source network='default'/>
        <model type='${cfg.nicModel}'/>
      </interface>
    '';

  usbHostdevXml = lib.concatStringsSep "\n" (
    map (
      dev: ''
        <hostdev mode='subsystem' type='usb' managed='yes'>
          <source>
            <vendor id='${dev.vendor}'/>
            <product id='${dev.product}'/>
          </source>
        </hostdev>
      ''
    )
    cfg.usbHostdevs
  );

  domainXmlTemplate = pkgs.writeText "${cfg.vmName}.xml.in" ''
    <domain type='kvm' xmlns:qemu='http://libvirt.org/schemas/domain/qemu/1.0'>
      <name>${cfg.vmName}</name>
      @DOMAIN_UUID_XML@
      <memory unit='KiB'>${toString memoryKib}</memory>
      <currentMemory unit='KiB'>${toString memoryKib}</currentMemory>
      <vcpu placement='static'>${toString vcpuCount}</vcpu>
      <cputune>
    ${vcpuPinXml}
        <emulatorpin cpuset='${cfg.hostCpus}'/>
      </cputune>
      @SMBIOS_SYSINFO_XML@
      <os>
        <type arch='x86_64' machine='q35'>hvm</type>
        <loader readonly='yes' secure='yes' type='pflash'>/etc/ovmf/edk2-x86_64-secure-code.fd</loader>
        <nvram template='/etc/ovmf/edk2-i386-vars.fd'>/var/lib/libvirt/qemu/nvram/${cfg.vmName}_VARS.fd</nvram>
        <smbios mode='sysinfo'/>
      </os>
      <features>
        <acpi/>
        <apic/>
        <hyperv mode='custom'>
          <relaxed state='on'/>
          <vapic state='on'/>
          <spinlocks state='on' retries='8191'/>
          <vpindex state='on'/>
          <synic state='on'/>
          <stimer state='on'>
            <direct state='on'/>
          </stimer>
          <frequencies state='on'/>
          <tlbflush state='on'/>
          <ipi state='on'/>
          <xmm_input state='on'/>
          <vendor_id state='on' value='AuthenticAMD'/>
        </hyperv>
        <kvm>
          <hidden state='on'/>
        </kvm>
        <vmport state='off'/>
        <smm state='on'/>
        <ioapic driver='kvm'/>
      </features>
      <cpu mode='host-passthrough' check='none' migratable='off'>
        <topology sockets='1' dies='1' clusters='1' cores='${toString (vcpuCount / 2)}' threads='2'/>
        <cache mode='passthrough'/>
        <maxphysaddr mode='passthrough'/>
        <feature policy='require' name='topoext'/>
        <feature policy='require' name='invtsc'/>
    ${lib.optionalString cfg.disableNestedSvm "    <feature policy='disable' name='svm'/>"}
      </cpu>
      <clock offset='localtime'>
        <timer name='rtc' tickpolicy='catchup'/>
        <timer name='pit' tickpolicy='delay'/>
        <timer name='hpet' present='no'/>
        <timer name='hypervclock' present='yes'/>
      </clock>
      <on_poweroff>destroy</on_poweroff>
      <on_reboot>destroy</on_reboot>
      <on_crash>destroy</on_crash>
      <pm>
        <suspend-to-mem enabled='no'/>
        <suspend-to-disk enabled='no'/>
      </pm>
      <devices>
        <emulator>/run/libvirt/nix-emulators/qemu-system-x86_64</emulator>
        <controller type='usb' index='0' model='qemu-xhci' ports='8'/>
        <controller type='pci' index='0' model='pcie-root'/>
        <controller type='pci' index='1' model='pcie-root-port'/>
    ${interfaceXml}
        <channel type='spicevmc'>
          <target type='virtio' name='com.redhat.spice.0'/>
        </channel>
        <input type='keyboard' bus='usb'/>
        <input type='mouse' bus='usb'/>
        <graphics type='spice' port='5900' autoport='no' listen='127.0.0.1'>
          <listen type='address' address='127.0.0.1'/>
          <image compression='off'/>
        </graphics>
        <sound model='ich9'>
          <audio id='1'/>
        </sound>
        <audio id='1' type='pipewire' runtimeDir='/run/user/${toString cfg.userUid}' timerPeriod='10000'>
          <input name='${cfg.vmName}-in' latency='22000' mixingEngine='yes' fixedSettings='yes'>
            <settings frequency='48000' channels='2' format='s16'/>
          </input>
          <output name='${cfg.vmName}-out' latency='22000' mixingEngine='yes' fixedSettings='yes'>
            <settings frequency='48000' channels='2' format='s16'/>
          </output>
        </audio>
        <video>
          @VIDEO_MODEL_XML@
        </video>
        @GPU_HOSTDEV_XML@
    ${nvmeHostdevXml}
    ${usbControllerHostdevXml}
    ${usbHostdevXml}
        <tpm model='tpm-crb'>
          <backend type='emulator' version='2.0'/>
        </tpm>
        <memballoon model='none'/>
      </devices>
      <qemu:commandline>
        <qemu:arg value='-fw_cfg'/>
        <qemu:arg value='name=opt/ovmf/X-PciMmio64Mb,string=65536'/>
        <qemu:arg value='-debugcon'/>
        <qemu:arg value='file:/run/user/${toString cfg.userUid}/${cfg.vmName}-ovmf.log'/>
        <qemu:arg value='-global'/>
        <qemu:arg value='isa-debugcon.iobase=0x402'/>
        <qemu:arg value='-device'/>
        <qemu:arg value='{"driver":"ivshmem-plain","id":"shmem0","memdev":"looking-glass"}'/>
        <qemu:arg value='-object'/>
        <qemu:arg value='{"qom-type":"memory-backend-file","id":"looking-glass","mem-path":"/dev/kvmfr0","size":${toString kvmfrBytes},"share":true}'/>
      </qemu:commandline>
    </domain>
  '';

  nvmeListBash = lib.concatMapStringsSep " " lib.escapeShellArg cfg.nvmePciAddresses;
  usbControllerListBash = lib.concatMapStringsSep " " lib.escapeShellArg cfg.usbControllerPciAddresses;

  qemuHook = pkgs.writeShellApplication {
    name = "win-vm-qemu-hook";
    runtimeInputs = [
      config.systemd.package
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.kmod
      pkgs.pciutils
      pkgs.psmisc
      pkgs.util-linux
    ];
    text = ''
      guest="''${1:-}"
      operation="''${2:-}"
      sub_op="''${3:-}"

      if [ "$guest" != "${cfg.vmName}" ]; then
        exit 0
      fi

      gpu_pci="${cfg.gpuPciAddress}"
      gpu_audio_pci="${cfg.gpuAudioPciAddress}"
      nvme_pcis=(${nvmeListBash})
      usb_controller_pcis=(${usbControllerListBash})

      domain_xml="$(cat || true)"
      has_gpu=1
      if [ -n "$domain_xml" ]; then
        if ! printf '%s\n' "$domain_xml" | grep -A 2 '<source>' | grep -q "domain='${gpuPci.domain}' bus='${gpuPci.bus}' slot='${gpuPci.slot}' function='${gpuPci.function}'"; then
          has_gpu=0
        fi
      fi

      bind_vfio() {
        local addr="$1"
        local resize_bar0="''${2:-}"
        local dev="/sys/bus/pci/devices/$addr"
        if [ ! -e "$dev" ]; then
          echo "win-vm hook: PCI device $addr not found" >&2
          exit 1
        fi
        if [ -w "$dev/power/control" ]; then
          echo on > "$dev/power/control"
        fi
        if [ -w "$dev/d3cold_allowed" ]; then
          echo 0 > "$dev/d3cold_allowed"
        fi
        if [ -L "$dev/driver" ]; then
          local cur
          cur="$(basename "$(readlink "$dev/driver")")"
          if [ "$cur" != "vfio-pci" ]; then
            echo "$addr" > "$dev/driver/unbind"
          fi
        fi
        if [ -n "$resize_bar0" ] && [ -w "$dev/resource0_resize" ]; then
          setpci -s "$addr" COMMAND=0x0000 || true
          echo "$resize_bar0" > "$dev/resource0_resize" || echo "win-vm hook: warning: failed to resize BAR0 of $addr to 2^$resize_bar0 MiB" >&2
        fi
        echo "vfio-pci" > "$dev/driver_override"
        if [ ! -L "$dev/driver" ]; then
          echo "$addr" > /sys/bus/pci/drivers/vfio-pci/bind
        fi
      }

      unbind_vfio() {
        local addr="$1"
        local dev="/sys/bus/pci/devices/$addr"
        if [ ! -e "$dev" ]; then
          return 0
        fi
        if [ -L "$dev/driver" ] && [ "$(basename "$(readlink "$dev/driver")")" = "vfio-pci" ]; then
          echo "$addr" > /sys/bus/pci/drivers/vfio-pci/unbind || true
        fi
        echo "" > "$dev/driver_override" || true
      }

      check_gpu_idle() {
        local nodes=()
        for p in \
          "/dev/dri/by-path/pci-$gpu_pci-card" \
          "/dev/dri/by-path/pci-$gpu_pci-render" \
          "/dev/kfd"; do
          if [ -e "$p" ]; then
            nodes+=("$(readlink -f "$p")")
          fi
        done
        if [ "''${#nodes[@]}" -gt 0 ]; then
          if fuser -v "''${nodes[@]}" >&2; then
            echo "win-vm hook: refusing to detach $gpu_pci because processes above still hold it open" >&2
            exit 1
          fi
        fi
      }

      check_nvme_unmounted() {
        local addr="$1"
        local dev="/sys/bus/pci/devices/$addr"
        if [ ! -d "$dev/nvme" ]; then
          return 0
        fi
        for blk_dir in "$dev"/nvme/nvme*/nvme*n*; do
          [ -d "$blk_dir" ] || continue
          local blk
          blk="$(basename "$blk_dir")"
          if grep -Eq "^/dev/''${blk}(p[0-9]+)?[[:space:]]" /proc/mounts; then
            echo "win-vm hook: refusing to detach $addr (/dev/$blk has mounted partitions)" >&2
            exit 1
          fi
          if grep -Eq "^/dev/''${blk}(p[0-9]+)?[[:space:]]" /proc/swaps; then
            echo "win-vm hook: refusing to detach $addr (/dev/$blk is used as swap)" >&2
            exit 1
          fi
        done
      }

      case "$operation/$sub_op" in
        prepare/begin)
          if [ "$has_gpu" = "1" ]; then
            check_gpu_idle
          fi
          for nvme in "''${nvme_pcis[@]}"; do
            check_nvme_unmounted "$nvme"
          done

          modprobe vfio-pci

          if [ "$has_gpu" = "1" ]; then
            bind_vfio "$gpu_pci" "${lib.optionalString (cfg.gpuBar0ResizeBits != null) (toString cfg.gpuBar0ResizeBits)}"
            bind_vfio "$gpu_audio_pci"
          fi
          for nvme in "''${nvme_pcis[@]}"; do
            bind_vfio "$nvme"
          done
          for usb_pci in "''${usb_controller_pcis[@]}"; do
            bind_vfio "$usb_pci"
          done

          systemctl set-property --runtime -- user.slice AllowedCPUs="${cfg.hostCpus}" || true
          systemctl set-property --runtime -- system.slice AllowedCPUs="${cfg.hostCpus}" || true
          systemctl set-property --runtime -- init.scope AllowedCPUs="${cfg.hostCpus}" || true
          ;;

        release/end)
          systemctl set-property --runtime -- user.slice AllowedCPUs="${cfg.allCpus}" || true
          systemctl set-property --runtime -- system.slice AllowedCPUs="${cfg.allCpus}" || true
          systemctl set-property --runtime -- init.scope AllowedCPUs="${cfg.allCpus}" || true

          # Reattach NVMe controllers back to the host nvme driver.
          for nvme in "''${nvme_pcis[@]}"; do
            unbind_vfio "$nvme"
            if [ -e "/sys/bus/pci/devices/$nvme" ]; then
              echo "$nvme" > /sys/bus/pci/drivers_probe || true
            fi
          done

          # Reattach passed-through USB controllers back to xhci_hcd.
          for usb_pci in "''${usb_controller_pcis[@]}"; do
            unbind_vfio "$usb_pci"
            if [ -e "/sys/bus/pci/devices/$usb_pci" ]; then
              echo "$usb_pci" > /sys/bus/pci/drivers_probe || true
            fi
          done

          # Leave GPU bound to vfio-pci on stop; use 'sudo win-vm reattach-gpu' to return it to amdgpu.
          ;;
      esac
    '';
  };

  smbiosGenerator = pkgs.writers.writePython3 "win-vm-smbios" {flakeIgnore = ["E501"];} ''
    import os
    import re
    import subprocess
    import sys
    from xml.sax.saxutils import escape


    def read_dmi(name):
        path = f"/sys/class/dmi/id/{name}"
        try:
            return open(path, "r", encoding="utf-8", errors="ignore").read().strip()
        except OSError:
            return ""


    def dmidecode_str(key):
        try:
            out = subprocess.check_output(
                ["dmidecode", "-s", key],
                stderr=subprocess.DEVNULL,
                text=True,
            ).strip()
            return out.splitlines()[0].strip() if out else ""
        except Exception:
            return ""


    def dmidecode_section(dmi_type):
        try:
            out = subprocess.check_output(
                ["dmidecode", "-t", str(dmi_type)],
                stderr=subprocess.DEVNULL,
                text=True,
            )
        except Exception:
            return {}
        fields = {}
        for line in out.splitlines():
            m = re.match(r"^\t([^:]+):\s*(.+?)\s*$", line)
            if m and m.group(1) not in fields:
                val = m.group(2)
                if val not in ("Not Specified", "Not Present", "None"):
                    fields[m.group(1)] = val
        return fields


    def dmidecode_oem_strings():
        try:
            out = subprocess.check_output(
                ["dmidecode", "-t", "11"],
                stderr=subprocess.DEVNULL,
                text=True,
            )
        except Exception:
            return []
        strings = []
        for line in out.splitlines():
            m = re.match(r"^\tString \d+:\s*(.+?)\s*$", line)
            if m:
                strings.append(m.group(1))
        return strings


    def pick(dmi_key, sysfs_name, sec=None, sec_key=None):
        if os.geteuid() == 0:
            if dmi_key:
                v = dmidecode_str(dmi_key)
                if v:
                    return v
            if sec and sec_key and sec.get(sec_key):
                return sec[sec_key]
        return read_dmi(sysfs_name) if sysfs_name else ""


    def render_section(tag, entries):
        lines = []
        for name, val in entries:
            if val:
                lines.append(
                    f"      <entry name='{escape(name)}'>{escape(val)}</entry>"
                )
        if not lines:
            return ""
        body = "\n".join(lines)
        return f"    <{tag}>\n{body}\n    </{tag}>"


    def main():
        t0 = dmidecode_section(0) if os.geteuid() == 0 else {}
        t1 = dmidecode_section(1) if os.geteuid() == 0 else {}
        t2 = dmidecode_section(2) if os.geteuid() == 0 else {}
        t3 = dmidecode_section(3) if os.geteuid() == 0 else {}
        oem = dmidecode_oem_strings() if os.geteuid() == 0 else []

        bios = render_section(
            "bios",
            [
                ("vendor", pick("bios-vendor", "bios_vendor", t0, "Vendor")),
                ("version", pick("bios-version", "bios_version", t0, "Version")),
                ("date", pick("bios-release-date", "bios_date", t0, "Release Date")),
                ("release", pick("bios-revision", "bios_release", t0, "BIOS Revision")),
            ],
        )

        # Omit 'uuid' here so libvirt binds Type 1 UUID to <domain><uuid>
        # without breaking swtpm state keyed by domain UUID.
        system = render_section(
            "system",
            [
                ("manufacturer", pick("system-manufacturer", "sys_vendor", t1, "Manufacturer")),
                ("product", pick("system-product-name", "product_name", t1, "Product Name")),
                ("version", pick("system-version", "product_version", t1, "Version")),
                ("serial", pick("system-serial-number", "product_serial", t1, "Serial Number")),
                ("sku", pick("system-sku-number", "product_sku", t1, "SKU Number")),
                ("family", pick("system-family", "product_family", t1, "Family")),
            ],
        )

        baseboard = render_section(
            "baseBoard",
            [
                ("manufacturer", pick("baseboard-manufacturer", "board_vendor", t2, "Manufacturer")),
                ("product", pick("baseboard-product-name", "board_name", t2, "Product Name")),
                ("version", pick("baseboard-version", "board_version", t2, "Version")),
                ("serial", pick("baseboard-serial-number", "board_serial", t2, "Serial Number")),
                ("asset", pick("baseboard-asset-tag", "board_asset_tag", t2, "Asset Tag")),
                ("location", pick(None, None, t2, "Location In Chassis")),
            ],
        )

        chassis = render_section(
            "chassis",
            [
                ("manufacturer", pick("chassis-manufacturer", "chassis_vendor", t3, "Manufacturer")),
                ("version", pick("chassis-version", "chassis_version", t3, "Version")),
                ("serial", pick("chassis-serial-number", "chassis_serial", t3, "Serial Number")),
                ("asset", pick("chassis-asset-tag", "chassis_asset_tag", t3, "Asset Tag")),
                ("sku", pick(None, None, t3, "SKU Number")),
            ],
        )

        oem_xml = ""
        if oem:
            oem_lines = "\n".join(f"      <entry>{escape(s)}</entry>" for s in oem)
            oem_xml = f"    <oemStrings>\n{oem_lines}\n    </oemStrings>"

        parts = [p for p in (bios, system, baseboard, chassis, oem_xml) if p]
        xml = "  <sysinfo type='smbios'>\n" + "\n".join(parts) + "\n  </sysinfo>\n"

        if len(sys.argv) > 1:
            with open(sys.argv[1], "w", encoding="utf-8") as fh:
                fh.write(xml)
        else:
            sys.stdout.write(xml)


    if __name__ == "__main__":
        main()
  '';

  winVmCli = pkgs.writeShellApplication {
    name = "win-vm";
    runtimeInputs = [
      config.systemd.package
      pkgs.coreutils
      pkgs.dmidecode
      pkgs.kmod
      pkgs.libvirt
      pkgs.looking-glass-client
      pkgs.psmisc
      pkgs.python3
      pkgs.util-linux
    ];
    text = ''
      vm="${cfg.vmName}"
      vbios="${cfg.vbiosPath}"
      smbios="${cfg.smbiosPath}"
      gpu_pci="${cfg.gpuPciAddress}"
      gpu_audio_pci="${cfg.gpuAudioPciAddress}"
      nvme_pcis=(${nvmeListBash})
      usb_controller_pcis=(${usbControllerListBash})

      define_vm() {
        local debug_display=0
        local no_gpu=0
        local no_rombar=0
        for arg in "$@"; do
          case "$arg" in
            --debug-display) debug_display=1 ;;
            --no-gpu) no_gpu=1; debug_display=1 ;;
            --no-rombar) no_rombar=1 ;;
            *)
              echo "unknown flag for define: $arg (expected --debug-display, --no-gpu, --no-rombar)" >&2
              exit 2
              ;;
          esac
        done

        local video_xml="<model type='none'/>"
        if [ "$debug_display" = "1" ]; then
          video_xml="<model type='vga' vram='16384' heads='1'/>"
          echo "Enabling temporary VGA debug display for virt-manager."
        fi

        # Ensure libvirt default NAT network is running and autostarted.
        if virsh --connect qemu:///system net-info default >/dev/null 2>&1; then
          virsh --connect qemu:///system net-autostart default >/dev/null 2>&1 || true
          virsh --connect qemu:///system net-start default >/dev/null 2>&1 || true
        fi

        local rom_xml=""
        local gpu_xml=""
        if [ "$no_gpu" = "1" ]; then
          echo "Omitting discrete GPU passthrough (--no-gpu)."
        else
          if [ "$no_rombar" = "1" ]; then
            rom_xml="<rom bar='off'/>"
            echo "Disabling GPU PCI Option ROM BAR (--no-rombar; OVMF GOP skipped, Windows driver initializes GPU)."
          elif [ -r "$vbios" ]; then
            rom_xml="<rom file='$vbios'/>"
            echo "Using VBIOS ROM: $vbios"
          else
            echo "No VBIOS ROM at $vbios (optional; run 'sudo win-vm dump-vbios' if needed)."
          fi
          gpu_xml="<hostdev mode='subsystem' type='pci' managed='no'><source><address domain='${gpuPci.domain}' bus='${gpuPci.bus}' slot='${gpuPci.slot}' function='${gpuPci.function}'/></source>$rom_xml<address type='pci' domain='0x0000' bus='0x01' slot='0x00' function='0x0' multifunction='on'/></hostdev><hostdev mode='subsystem' type='pci' managed='no'><source><address domain='${gpuAudioPci.domain}' bus='${gpuAudioPci.bus}' slot='${gpuAudioPci.slot}' function='${gpuAudioPci.function}'/></source><address type='pci' domain='0x0000' bus='0x01' slot='0x00' function='0x1'/></hostdev>"
        fi

        local uuid_xml=""
        local existing_uuid
        existing_uuid="$(virsh --connect qemu:///system domuuid "$vm" 2>/dev/null || true)"
        if [ -n "$existing_uuid" ]; then
          uuid_xml="<uuid>$existing_uuid</uuid>"
        fi

        local smbios_file
        if [ -r "$smbios" ]; then
          smbios_file="$smbios"
          echo "Using dumped SMBIOS XML: $smbios"
        else
          smbios_file="$(mktemp /tmp/win-vm-smbios.XXXXXX)"
          "${smbiosGenerator}" "$smbios_file"
          echo "Using live /sys/class/dmi/id SMBIOS (run 'sudo win-vm dump-smbios' to include dmidecode serials & OEM strings)."
        fi

        local tmp_xml
        tmp_xml="$(mktemp /tmp/win-vm-xml.XXXXXX)"
        trap 'rm -f "$tmp_xml"; [ "$smbios_file" != "$smbios" ] && rm -f "$smbios_file" || true' RETURN
        python3 - "${domainXmlTemplate}" "$tmp_xml" "$uuid_xml" "$video_xml" "$gpu_xml" "$smbios_file" <<'PY'
      import sys
      tpl, out_path, uuid_xml, video_xml, gpu_xml, smbios_path = sys.argv[1:7]
      text = open(tpl, "r", encoding="utf-8").read()
      smbios_xml = open(smbios_path, "r", encoding="utf-8").read().rstrip("\n")
      text = (
          text.replace("@DOMAIN_UUID_XML@", uuid_xml)
          .replace("@VIDEO_MODEL_XML@", video_xml)
          .replace("@GPU_HOSTDEV_XML@", gpu_xml)
          .replace("@SMBIOS_SYSINFO_XML@", smbios_xml)
      )
      open(out_path, "w", encoding="utf-8").write(text)
      PY
        virsh --connect qemu:///system define "$tmp_xml"
      }

      dump_smbios() {
        if [ "$(id -u)" -ne 0 ]; then
          echo "win-vm dump-smbios must be run as root (e.g. sudo win-vm dump-smbios)" >&2
          exit 1
        fi
        mkdir -p "$(dirname "$smbios")"
        "${smbiosGenerator}" "$smbios"
        chmod 0644 "$smbios"
        echo "Wrote dmidecode SMBIOS XML to $smbios:"
        cat "$smbios"
      }

      dump_vbios() {
        if [ "$(id -u)" -ne 0 ]; then
          echo "win-vm dump-vbios must be run as root (e.g. sudo win-vm dump-vbios)" >&2
          exit 1
        fi
        local rom="/sys/bus/pci/devices/$gpu_pci/rom"
        if [ ! -e "$rom" ]; then
          echo "ROM sysfs node not found: $rom" >&2
          exit 1
        fi
        mkdir -p "$(dirname "$vbios")"
        echo 1 > "$rom"
        trap 'echo 0 > "$rom" 2>/dev/null || true' RETURN
        cat "$rom" > "$vbios"
        chmod 0644 "$vbios"
        local size
        size="$(stat -c%s "$vbios")"
        echo "Dumped $size bytes to $vbios"
        if [ "$size" -lt 32768 ]; then
          echo "WARNING: ROM file looks unexpectedly small ($size bytes)." >&2
          exit 1
        fi
      }

      unbind_gpu() {
        if [ "$(id -u)" -ne 0 ]; then
          echo "win-vm unbind-gpu must be run as root (e.g. sudo win-vm unbind-gpu)" >&2
          exit 1
        fi
        local state
        state="$(virsh --connect qemu:///system domstate "$vm" 2>/dev/null || echo 'shut off')"
        if [ "$state" != "shut off" ] && [ "$state" != "not defined" ]; then
          echo "Refusing to unbind GPU while VM '$vm' is $state; shut it down first." >&2
          exit 1
        fi

        local nodes=()
        for p in \
          "/dev/dri/by-path/pci-$gpu_pci-card" \
          "/dev/dri/by-path/pci-$gpu_pci-render" \
          "/dev/kfd"; do
          if [ -e "$p" ]; then
            nodes+=("$(readlink -f "$p")")
          fi
        done
        if [ "''${#nodes[@]}" -gt 0 ]; then
          if fuser -v "''${nodes[@]}" >&2; then
            echo "Refusing to unbind GPU because processes above still hold $gpu_pci open." >&2
            exit 1
          fi
        fi

        modprobe vfio-pci
        for addr in "$gpu_pci" "$gpu_audio_pci"; do
          local dev="/sys/bus/pci/devices/$addr"
          if [ -L "$dev/driver" ]; then
            local cur
            cur="$(basename "$(readlink "$dev/driver")")"
            if [ "$cur" != "vfio-pci" ]; then
              echo "$addr" > "$dev/driver/unbind"
            fi
          fi
          echo "vfio-pci" > "$dev/driver_override"
          if [ ! -L "$dev/driver" ]; then
            echo "$addr" > /sys/bus/pci/drivers/vfio-pci/bind
          fi
        done
        echo "Bound $gpu_pci and $gpu_audio_pci to vfio-pci."
      }

      reattach_gpu() {
        if [ "$(id -u)" -ne 0 ]; then
          echo "win-vm reattach-gpu must be run as root (e.g. sudo win-vm reattach-gpu)" >&2
          exit 1
        fi
        local state
        state="$(virsh --connect qemu:///system domstate "$vm" 2>/dev/null || echo 'shut off')"
        if [ "$state" != "shut off" ] && [ "$state" != "not defined" ]; then
          echo "Refusing to reattach GPU while VM '$vm' is $state; shut it down first." >&2
          exit 1
        fi

        # Navi 31 reattach: unbind vfio-pci, remove both functions from the
        # PCI tree, and rescan so amdgpu re-initializes cleanly.
        for addr in "$gpu_audio_pci" "$gpu_pci"; do
          local dev="/sys/bus/pci/devices/$addr"
          if [ ! -e "$dev" ]; then
            continue
          fi
          if [ -L "$dev/driver" ] && [ "$(basename "$(readlink "$dev/driver")")" = "vfio-pci" ]; then
            echo "$addr" > /sys/bus/pci/drivers/vfio-pci/unbind || true
          fi
          echo "" > "$dev/driver_override" || true
        done

        [ -w "/sys/bus/pci/devices/$gpu_audio_pci/remove" ] && echo 1 > "/sys/bus/pci/devices/$gpu_audio_pci/remove" || true
        [ -w "/sys/bus/pci/devices/$gpu_pci/remove" ] && echo 1 > "/sys/bus/pci/devices/$gpu_pci/remove" || true
        sleep 1
        echo 1 > /sys/bus/pci/rescan

        for _ in $(seq 30); do
          if [ -e "/dev/dri/by-path/pci-$gpu_pci-render" ]; then
            break
          fi
          if [ -L "/sys/bus/pci/devices/$gpu_pci/driver" ] && [ "$(basename "$(readlink "/sys/bus/pci/devices/$gpu_pci/driver")")" = "vfio-pci" ]; then
            break
          fi
          sleep 0.2
        done

        if [ -L "/sys/bus/pci/devices/$gpu_pci/driver" ] && [ "$(basename "$(readlink "/sys/bus/pci/devices/$gpu_pci/driver")")" = "amdgpu" ]; then
          for addr in "$gpu_pci" "$gpu_audio_pci"; do
            [ -w "/sys/bus/pci/devices/$addr/d3cold_allowed" ] && echo 1 > "/sys/bus/pci/devices/$addr/d3cold_allowed" || true
            [ -w "/sys/bus/pci/devices/$addr/power/control" ] && echo auto > "/sys/bus/pci/devices/$addr/power/control" || true
          done
        fi

        for addr in "$gpu_pci" "$gpu_audio_pci"; do
          local drv="none"
          if [ -L "/sys/bus/pci/devices/$addr/driver" ]; then
            drv="$(basename "$(readlink "/sys/bus/pci/devices/$addr/driver")")"
          fi
          echo "  $addr: driver=$drv"
        done
      }

      cold_reset() {
        unbind_gpu
        echo "Hands off keyboard/mouse for 2s; entering ACPI S3 (deep) sleep for 8s via rtcwake to power-cycle the PCIe slot..."
        sleep 2
        rtcwake -m mem -s 8
        echo "Woke from S3. $gpu_pci is still on vfio-pci (untouched by amdgpu). Run 'win-vm start' now."
      }

      show_status() {
        echo "VM ($vm): $(virsh --connect qemu:///system domstate "$vm" 2>/dev/null || echo 'not defined')"
        for addr in "$gpu_pci" "${cfg.gpuAudioPciAddress}" "''${nvme_pcis[@]}" "''${usb_controller_pcis[@]}"; do
          local drv="none"
          if [ -L "/sys/bus/pci/devices/$addr/driver" ]; then
            drv="$(basename "$(readlink "/sys/bus/pci/devices/$addr/driver")")"
          fi
          echo "  $addr: driver=$drv"
        done
        if [ -e /dev/kvmfr0 ]; then
          ls -l /dev/kvmfr0
        else
          echo "  /dev/kvmfr0: absent"
        fi
        if [ -r "$vbios" ]; then
          echo "  VBIOS: $vbios ($(stat -c%s "$vbios") bytes)"
        else
          echo "  VBIOS: not dumped ($vbios)"
        fi
        if [ -r "$smbios" ]; then
          echo "  SMBIOS: $smbios (dmidecode dump)"
        else
          echo "  SMBIOS: live /sys/class/dmi/id (run 'sudo win-vm dump-smbios' for full dmidecode)"
        fi
      }

      cmd="''${1:-status}"
      shift || true

      case "$cmd" in
        define)
          define_vm "$@"
          ;;
        start)
          if ! virsh --connect qemu:///system dominfo "$vm" >/dev/null 2>&1; then
            define_vm
          fi
          virsh --connect qemu:///system start "$vm"
          ;;
        stop|shutdown)
          virsh --connect qemu:///system shutdown "$vm"
          ;;
        destroy|force-stop)
          virsh --connect qemu:///system destroy "$vm"
          ;;
        lg|looking-glass)
          exec looking-glass-client "$@"
          ;;
        dump-vbios)
          dump_vbios
          ;;
        dump-smbios)
          dump_smbios
          ;;
        unbind-gpu)
          unbind_gpu
          ;;
        reattach-gpu)
          reattach_gpu
          ;;
        cold-reset)
          cold_reset
          ;;
        status)
          show_status
          ;;
        *)
          echo "usage: win-vm [define [--debug-display] [--no-gpu] [--no-rombar]|start|stop|destroy|lg|dump-vbios|dump-smbios|unbind-gpu|reattach-gpu|cold-reset|status]" >&2
          exit 2
          ;;
      esac
    '';
  };

  kvmfrUdevRule = pkgs.writeTextFile {
    name = "kvmfr-udev-rules";
    destination = "/lib/udev/rules.d/99-kvmfr.rules";
    text = ''
      SUBSYSTEM=="kvmfr", OWNER="${cfg.user}", GROUP="kvm", MODE="0660"
    '';
  };
in {
  options.universe.win-vm = {
    enable = lib.mkEnableOption "Dynamic GPU + NVMe passthrough Windows VM with Looking Glass B7";

    vmName = lib.mkOption {
      type = lib.types.str;
      default = "win11";
      description = "Libvirt domain name.";
    };

    user = lib.mkOption {
      type = lib.types.str;
      example = "aurelia";
      description = "Desktop user owning /dev/kvmfr0, PipeWire audio, and Looking Glass.";
    };

    userUid = lib.mkOption {
      type = lib.types.int;
      default = 1000;
      description = "Numeric UID of `user` for the PipeWire runtimeDir.";
    };

    gpuPciAddress = lib.mkOption {
      type = lib.types.str;
      example = "0000:03:00.0";
      description = "PCI address of the discrete GPU to pass through.";
    };

    gpuAudioPciAddress = lib.mkOption {
      type = lib.types.str;
      example = "0000:03:00.1";
      description = "PCI address of the discrete GPU's HDMI/DP audio function.";
    };

    gpuBar0ResizeBits = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.unsigned;
      default = null;
      description = "Optional power-of-2 MiB size (resource0_resize) to shrink the GPU's BAR0 to before binding vfio-pci (e.g. 8 = 256 MiB; restored on PCI rescan). Null leaves host ReBAR size unchanged.";
    };

    disableNestedSvm = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Hide AMD SVM from the guest so bare-metal Windows 11 does not boot nested Hyper-V/VBS inside KVM (huge performance win). Set to false if you need nested virtualization or VBS inside the VM.";
    };

    nvmePciAddresses = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      example = ["0000:07:00.0" "0000:04:00.0"];
      description = "PCI addresses of NVMe controllers to pass through. The first entry gets boot order 1.";
    };

    usbControllerPciAddresses = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      example = ["0000:6e:00.4"];
      description = "PCI addresses of USB controllers to pass through via VFIO.";
    };

    vbiosPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/libvirt/vbios/dgpu.rom";
      description = "Path to an optional VBIOS ROM dump included automatically by `win-vm define` when present.";
    };

    smbiosPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/libvirt/vbios/smbios.xml";
      description = "Path to a cached dmidecode `<sysinfo type='smbios'>` XML dump created by `sudo win-vm dump-smbios`. Falls back to live `/sys/class/dmi/id` if absent.";
    };

    memoryMiB = lib.mkOption {
      type = lib.types.ints.positive;
      default = 24576;
      description = "Guest RAM in MiB.";
    };

    vcpuPins = lib.mkOption {
      type = lib.types.listOf lib.types.ints.unsigned;
      default = [2 10 3 11 4 12 5 13 6 14 7 15];
      description = "Host logical CPUs pinned to vCPU 0..N-1 (ordered as SMT sibling pairs).";
    };

    hostCpus = lib.mkOption {
      type = lib.types.str;
      default = "0,1,8,9";
      description = "Host logical CPUs reserved for Linux and QEMU emulator threads while the VM runs.";
    };

    allCpus = lib.mkOption {
      type = lib.types.str;
      default = "0-15";
      description = "Full host logical CPU range restored when the VM stops.";
    };

    kvmfrSizeMiB = lib.mkOption {
      type = lib.types.ints.positive;
      default = 128;
      description = "Static size of /dev/kvmfr0 in MiB (128 MiB covers 3440x1440 SDR and HDR).";
    };

    virtualNic = lib.mkOption {
      type = lib.types.enum ["nat" "bridge" "none"];
      default = "nat";
      description = "Virtual NIC mode: 'nat' (libvirt default), 'bridge' (lanBridge), or 'none' (e.g. when passing through a physical NIC).";
    };

    nicModel = lib.mkOption {
      type = lib.types.enum ["e1000e" "virtio"];
      default = "e1000e";
      description = "Virtual NIC model ('e1000e' uses Windows inbox drivers; switch to 'virtio' after installing VirtIO guest tools).";
    };

    lanBridge = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "br0";
      description = "Host Linux bridge interface (e.g. 'br0') when virtualNic = 'bridge'.";
    };

    usbHostdevs = lib.mkOption {
      type = lib.types.listOf (lib.types.submodule {
        options = {
          vendor = lib.mkOption {
            type = lib.types.str;
            example = "0x0bda";
          };
          product = lib.mkOption {
            type = lib.types.str;
            example = "0x8156";
          };
        };
      });
      default = [];
      description = "USB devices passed directly to the VM (e.g. a dedicated USB Ethernet adapter).";
    };

    unmanagedNetworkMacs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      example = ["00:e0:4c:68:00:85"];
      description = "MAC addresses marked unmanaged in NetworkManager and systemd-networkd so the host never claims dedicated VM NICs.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.universe.libvirt.enable;
        message = "universe.win-vm requires universe.libvirt.enable = true.";
      }
      {
        assertion = cfg.nvmePciAddresses != [];
        message = "universe.win-vm requires at least one NVMe PCI address in nvmePciAddresses.";
      }
      {
        assertion = lib.mod vcpuCount 2 == 0;
        message = "universe.win-vm: vcpuPins must have an even number of logical CPUs (SMT sibling pairs).";
      }
      {
        assertion = cfg.virtualNic != "bridge" || cfg.lanBridge != null;
        message = "universe.win-vm: lanBridge must be set when virtualNic = 'bridge'.";
      }
    ];

    networking.networkmanager.unmanaged = map (mac: "mac:${mac}") cfg.unmanagedNetworkMacs;
    systemd.network.networks = lib.mkIf (cfg.unmanagedNetworkMacs != []) {
      "05-win-vm-unmanaged" = {
        matchConfig.MACAddress = cfg.unmanagedNetworkMacs;
        linkConfig.Unmanaged = true;
      };
    };

    boot.extraModulePackages = [config.boot.kernelPackages.kvmfr];
    boot.kernelModules = ["vfio_pci" "kvmfr"];
    boot.extraModprobeConfig = ''
      options kvmfr static_size_mb=${toString cfg.kvmfrSizeMiB}
      options kvm ignore_msrs=1 report_ignored_msrs=0
    '';

    services.udev.packages = [kvmfrUdevRule];

    systemd.services.libvirtd-config = {
      serviceConfig.RemainAfterExit = true;
      restartTriggers = [qemuHook];
    };

    virtualisation.libvirtd = {
      allowedBridges = lib.mkIf (cfg.virtualNic == "bridge" && cfg.lanBridge != null) ["virbr0" cfg.lanBridge];
      hooks.qemu.win-vm = lib.getExe qemuHook;
      qemu.verbatimConfig = ''
        namespaces = []
        user = "${cfg.user}"
        group = "kvm"
        remember_owner = 0
        cgroup_device_acl = [
          "/dev/null", "/dev/full", "/dev/zero",
          "/dev/random", "/dev/urandom",
          "/dev/ptmx", "/dev/kvm",
          "/dev/rtc", "/dev/hpet",
          "/dev/vfio/vfio",
          "/dev/kvmfr0"
        ]
      '';
    };

    environment.etc."looking-glass-client.ini".text = ''
      [app]
      shmFile=/dev/kvmfr0

      [win]
      title=${cfg.vmName} (Looking Glass)
      jitRender=no
      dontUpscale=yes

      [egl]
      vsync=yes
      doubleBuffer=yes
      multisample=no

      [spice]
      enable=yes
      audio=no

      [input]
      rawMouse=yes
      escapeKey=KEY_SCROLLLOCK
    '';

    environment.systemPackages = [
      pkgs.looking-glass-client
      winVmCli
    ];
  };
}
